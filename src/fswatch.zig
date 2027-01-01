//! Watch one directory tree for changes that warrant another look. Start
//! the watcher before the first scan. The kernel can combine events, omit
//! transient files or lose an entire batch. Reconcile against the filesystem.
//! Use periodic scans for changes outside the native notification contract.

const std = @import("std");
const Io = std.Io;
const Allocator = std.mem.Allocator;
const testing = std.testing;
const builtin = @import("builtin");

const core = @import("fswatch/core.zig");
const darwin_backend = @import("fswatch/darwin.zig");
const linux_backend = @import("fswatch/linux.zig");

const native = switch (builtin.os.tag) {
    .linux => linux_backend,
    .macos => darwin_backend,
    else => @compileError("fswatch requires Linux or macOS"),
};

pub const Options = core.Options;
pub const Batch = core.Batch;
pub const Change = core.Change;

pub const InitError = Io.Dir.OpenError || native.InitError || error{
    /// The path is relative or contains an embedded zero byte.
    InvalidRoot,
    /// The OS did not return an identity for the open root.
    RootUnavailable,
    /// The path no longer identifies the open directory after registration.
    RootChanged,
};

/// Propagate `error.Canceled` from the task that owns the watcher.
pub const NextError = Io.Cancelable || error{
    /// The native descriptor failed. Discard the watcher and start again.
    ReadFailed,
};

/// `error.ConcurrencyUnavailable` means the Io cannot wait for readiness.
/// A caller with a native event loop can use `readinessFd` and `next`.
pub const WaitError = NextError || Io.ConcurrentError;

/// A single consumer owns the watcher. Calls must not overlap. The allocator
/// and the native Io implementation must outlive the watcher.
pub const Watcher = struct {
    gpa: Allocator,
    io: Io,
    path: [:0]const u8,
    root: Io.Dir,
    identity: Identity,
    backend: native.Backend,
    detached: bool,

    /// Copy the absolute path and open the root. A symlink at the root
    /// resolves to its target. A different target invalidates the binding.
    pub fn init(gpa: Allocator, io: Io, root: [:0]const u8, options: Options) InitError!Watcher {
        if (!Io.Dir.path.isAbsolute(root)) return error.InvalidRoot;
        if (std.mem.findScalar(u8, root, 0) != null) return error.InvalidRoot;
        try io.checkCancel();
        const path = try gpa.dupeSentinel(u8, root, 0);
        errdefer gpa.free(path);
        const dir: Io.Dir = try .openDirAbsolute(io, path, .{ .iterate = true });
        errdefer dir.close(io);
        const identity = identify(.{ .handle = dir.handle }) orelse return error.RootUnavailable;
        var backend = try native.Backend.init(gpa, io, dir, path, options);
        errdefer backend.deinit();
        try io.checkCancel();
        if (!identity.matches(path)) return error.RootChanged;
        return .{
            .gpa = gpa,
            .io = io,
            .path = path,
            .root = dir,
            .identity = identity,
            .backend = backend,
            .detached = false,
        };
    }

    /// Stop native delivery and release all borrowed batches.
    pub fn deinit(self: *Watcher) void {
        self.backend.deinit();
        self.root.close(self.io);
        self.gpa.free(self.path);
        self.* = undefined;
    }

    /// Compare an open directory with the root identity saved at init.
    /// Return false if the OS cannot identify the directory. This does not
    /// check the path or change watcher state. If a scanner keeps its own
    /// directory open, compare it after each init and use `checkRoot` to
    /// detect later path changes.
    pub fn matchesRoot(self: *const Watcher, dir: Io.Dir) bool {
        const other = identify(.{ .handle = dir.handle }) orelse return false;
        return std.meta.eql(self.identity, other);
    }

    /// Check the path against the open directory, even when the descriptor
    /// stays quiet. Failure is terminal. Never treat a lost root as empty.
    /// This check cannot prevent a subsequent replacement during a scan.
    pub fn checkRoot(self: *Watcher) bool {
        if (!self.detached and !self.identity.matches(self.path)) self.detached = true;
        return !self.detached;
    }

    /// Borrow the descriptor for a readability poll. Do not read or close
    /// it. Drain with `next` until null before each wait. Use a finite wait
    /// to check root identity even if the kernel reports no events.
    pub fn readinessFd(self: *Watcher) std.posix.fd_t {
        return self.backend.readinessFd();
    }

    /// Return a batch without a wait for new events, or null if drained.
    /// Directory registration and identity checks can perform filesystem I/O.
    /// Finish each batch before the next call, which invalidates its slices.
    /// After an error discard this watcher and establish coverage anew.
    pub fn next(self: *Watcher) NextError!?Batch {
        try self.io.checkCancel();
        if (!self.checkRoot()) return .root_changed;
        const batch = try self.backend.next() orelse return null;
        if (batch == .root_changed) self.detached = true;
        return batch;
    }

    /// Wait for a batch with the Io from `init`. Cancellation ends the
    /// watch task. Use `defer watcher.deinit()` in that task.
    pub fn wait(self: *Watcher) WaitError!Batch {
        return self.waitTimeout(.none) catch |err| switch (err) {
            error.Timeout => unreachable,
            else => |e| return e,
        };
    }

    /// Like `wait`, but limit the idle wait. After `error.Timeout` the
    /// watcher remains usable. The timeout does not limit registration work.
    /// As with `next`, finish the previous batch before this call.
    pub fn waitTimeout(self: *Watcher, timeout: Io.Timeout) (WaitError || Io.Timeout.Error)!Batch {
        const deadline = timeout.toTimestamp(self.io);
        while (true) {
            if (try self.next()) |batch| return batch;
            // Even a quiet stream can lose its root. A finite timeout also
            // selects poll rather than a direct nonblocking read in Io.Threaded.
            const interval: Io.Clock.Duration = .{ .clock = .awake, .raw = .fromSeconds(1) };
            if (deadline) |end| {
                const remaining = end.durationFromNow(self.io).raw;
                if (remaining.toNanoseconds() <= 0) return error.Timeout;
                // Threaded rounds poll timeouts down to whole milliseconds.
                // Avoid a busy loop over the last fraction of a millisecond.
                if (remaining.toMilliseconds() == 0) {
                    try end.wait(self.io);
                    continue;
                }
                if (remaining.toNanoseconds() <= interval.raw.toNanoseconds()) {
                    try self.waitRead(.{ .deadline = end });
                    continue;
                }
            }
            try self.waitRead(.{ .duration = interval });
        }
    }

    fn waitRead(self: *Watcher, timeout: Io.Timeout) WaitError!void {
        var wake: [1]u8 = undefined;
        const buffer: []u8 = if (builtin.os.tag == .linux) self.backend.buffer else &wake;
        const buffers = [_][]u8{buffer};
        var storage: [1]Io.Operation.Storage = undefined;
        var ops: Io.Batch = .init(&storage);
        ops.addAt(0, .{ .file_read_streaming = .{
            .file = .{ .handle = self.readinessFd(), .flags = .{ .nonblocking = true } },
            .data = &buffers,
        } });
        // A read can win a race with the timer. Reap it before the stack
        // storage expires and never discard a completed inotify read.
        const result = ops.awaitConcurrent(self.io, timeout);
        ops.cancel(self.io);
        result catch |err| switch (err) {
            error.Timeout => {},
            else => |e| return e,
        };
        const completion = ops.next() orelse return;
        const len = completion.result.file_read_streaming catch |err| switch (err) {
            error.WouldBlock => return error.ConcurrencyUnavailable,
            else => return error.ReadFailed,
        };
        if (builtin.os.tag == .linux and len != 0) try self.backend.acceptRead(len);
    }
};

const Identity = struct {
    device: u64,
    inode: u64,
    mount: ?u64,

    fn matches(self: Identity, path: [:0]const u8) bool {
        const current = identify(.{ .path = path }) orelse return false;
        return std.meta.eql(self, current);
    }
};

const Source = union(enum) { handle: std.posix.fd_t, path: [:0]const u8 };

// Io.File.Stat exposes the inode without the device. Equal inode numbers
// on different filesystems are common, especially at mount points.
fn identify(source: Source) ?Identity {
    if (builtin.os.tag == .linux) {
        const linux = std.os.linux;
        var info: linux.Statx = undefined;
        const request: linux.STATX = .{ .INO = true, .MNT_ID = true };
        const rc = switch (source) {
            .handle => |fd| linux.statx(fd, "", linux.AT.EMPTY_PATH, request, &info),
            .path => |path| linux.statx(linux.AT.FDCWD, path.ptr, 0, request, &info),
        };
        if (linux.errno(rc) != .SUCCESS or !info.mask.INO) return null;
        return .{
            .device = (@as(u64, info.dev_major) << 32) | info.dev_minor,
            .inode = info.ino,
            .mount = if (info.mask.MNT_ID) info.mnt_id else null,
        };
    }
    var info: std.c.Stat = undefined;
    const rc = switch (source) {
        .handle => |fd| std.c.fstat(fd, &info),
        .path => |path| std.c.stat(path.ptr, &info),
    };
    if (rc != 0) return null;
    return .{ .device = @as(u32, @bitCast(info.dev)), .inode = info.ino, .mount = null };
}

test {
    testing.refAllDecls(@This());
    _ = @import("fswatch/integration_test.zig");
}

test "reject relative and truncated paths before opening the root" {
    const gpa = testing.allocator;
    const io = testing.io;
    try testing.expectError(error.InvalidRoot, Watcher.init(gpa, io, "relative", .default));
    try testing.expectError(error.InvalidRoot, Watcher.init(gpa, io, "/tmp\x00/other", .default));
}

test "a root symlink cannot silently switch the watcher to another tree" {
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io, "first");
    try tmp.dir.createDirPath(io, "second");
    try tmp.dir.symLink(io, "first", "link", .{});
    var buf: [Io.Dir.max_path_bytes]u8 = undefined;
    const n = try tmp.dir.realPath(io, &buf);
    const path = try testing.allocator.printSentinel("{s}/link", .{buf[0..n]}, 0);
    defer testing.allocator.free(path);
    var watcher: Watcher = try .init(testing.allocator, io, path, .default);
    defer watcher.deinit();
    try testing.expect(watcher.checkRoot());
    try tmp.dir.symLink(io, "second", "replacement", .{});
    try tmp.dir.rename("replacement", tmp.dir, "link", io);
    try testing.expect(!watcher.checkRoot());
    try testing.expect((try watcher.next()).? == .root_changed);
}

test "a replacement before init passes checkRoot but differs from the scanner root" {
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDir(io, "tree", .default_dir);
    const scanner = try tmp.dir.openDir(io, "tree", .{ .iterate = true });
    defer scanner.close(io);
    const path = try tmp.dir.realPathFileAlloc(io, "tree", testing.allocator);
    defer testing.allocator.free(path);
    try tmp.dir.rename("tree", tmp.dir, "old", io);
    try tmp.dir.createDir(io, "tree", .default_dir);
    var watcher: Watcher = try .init(testing.allocator, io, path, .default);
    defer watcher.deinit();
    try testing.expect(watcher.checkRoot());
    try testing.expect(!watcher.matchesRoot(scanner));
    const replacement = try tmp.dir.openDir(io, "tree", .{});
    defer replacement.close(io);
    try testing.expect(watcher.matchesRoot(replacement));
    try testing.expect(watcher.checkRoot());
    try tmp.dir.rename("tree", tmp.dir, "new", io);
    try testing.expect(!watcher.checkRoot());
    try testing.expect(watcher.matchesRoot(replacement));
}

test "cancel an idle stream without a filesystem wakeup" {
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const path = try tmp.dir.realPathFileAlloc(io, ".", testing.allocator);
    defer testing.allocator.free(path);
    const Task = struct {
        fn run(root: [:0]const u8, ready: *Io.Event) !void {
            var watcher: Watcher = try .init(testing.allocator, testing.io, root, .default);
            defer watcher.deinit();
            ready.set(testing.io);
            while (true) switch (try watcher.wait()) {
                .changes, .rescan => continue,
                else => return error.UnexpectedRootLoss,
            };
        }
    };
    var ready: Io.Event = .unset;
    var future = try io.concurrent(Task.run, .{ path, &ready });
    defer _ = future.cancel(io) catch {};
    try ready.waitTimeout(io, .{ .duration = .{ .clock = .awake, .raw = .fromSeconds(5) } });
    try io.sleep(.fromMilliseconds(20), .awake);
    try testing.expectError(error.Canceled, future.cancel(io));
}

test "a timed out wait can receive a later edit" {
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const path = try tmp.dir.realPathFileAlloc(io, ".", testing.allocator);
    defer testing.allocator.free(path);
    var watcher: Watcher = try .init(testing.allocator, io, path, .default);
    defer watcher.deinit();
    const short: Io.Timeout = .{ .duration = .{ .clock = .awake, .raw = .fromMilliseconds(10) } };
    // FSEvents can replay activity from just before init. Find a quiet interval.
    for (0..16) |_| {
        const batch = watcher.waitTimeout(short) catch |err| switch (err) {
            error.Timeout => break,
            else => return err,
        };
        if (batch == .root_changed or batch == .rebuild) return error.UnexpectedRootLoss;
    } else return error.ExpectedTimeout;
    const Task = struct {
        fn write(dir: Io.Dir) !void {
            try testing.io.sleep(.fromMilliseconds(25), .awake);
            try dir.writeFile(testing.io, .{ .sub_path = "edit", .data = "x" });
        }
    };
    var future = try io.concurrent(Task.write, .{tmp.dir});
    defer _ = future.cancel(io) catch {};
    const timeout: Io.Timeout = .{ .duration = .{ .clock = .awake, .raw = .fromSeconds(5) } };
    const deadline = timeout.toDeadline(io);
    while (true) switch (try watcher.waitTimeout(deadline)) {
        .changes => |changes| for (changes) |change| switch (change) {
            .path => |name| if (std.mem.eql(u8, name, "edit")) return future.await(io),
            .subtree => {},
        },
        .rescan => continue,
        else => return error.UnexpectedRootLoss,
    };
}

test "a completed read survives a simultaneous timeout" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const path = try tmp.dir.realPathFileAlloc(io, ".", testing.allocator);
    defer testing.allocator.free(path);
    const Race = struct {
        fn complete(
            userdata: ?*anyopaque,
            ops: *Io.Batch,
            timeout: Io.Timeout,
        ) Io.Batch.AwaitConcurrentError!void {
            try testing.io.vtable.batchAwaitConcurrent(userdata, ops, timeout);
            return error.Timeout;
        }
    };
    var table = io.vtable.*;
    table.batchAwaitConcurrent = Race.complete;
    const controlled: Io = .{ .userdata = io.userdata, .vtable = &table };
    var watcher: Watcher = try .init(testing.allocator, controlled, path, .default);
    defer watcher.deinit();
    try tmp.dir.writeFile(io, .{ .sub_path = "winner", .data = "x" });
    try watcher.waitRead(.{ .duration = .{ .clock = .awake, .raw = .fromSeconds(1) } });
    const batch = try watcher.next() orelse return error.LostRead;
    try testing.expectEqualStrings("winner", batch.changes[0].path);
}
