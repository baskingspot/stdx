//! Darwin FSEvents backend for `stdx.fswatch`.
//!
//! FSEvents watches a directory tree recursively by path string. The borrowed
//! root descriptor supplies the canonical path through `F_GETPATH` and anchors
//! the identity check owned by the public wrapper. Event paths are mapped back
//! to root-relative bytes through cached aliases; an unmappable path latches
//! `.rescan` rather than disappearing.
//!
//! A private serial GCD queue runs the callback. The callback copies bounded
//! hints into the shared `core.Queue` and writes one byte to a nonblocking
//! wake pipe, so the consumer polls the pipe for readability and drains with
//! `next`. Teardown stops and invalidates the stream, drains in-flight
//! callbacks with a queue barrier, then releases the stream and all state.

const std = @import("std");
const c = std.c;
const dispatch = c.dispatch;
const Io = std.Io;
const mem = std.mem;
const Allocator = mem.Allocator;
const posix = std.posix;
const testing = std.testing;
const builtin = @import("builtin");

const sync = @import("../sync.zig");
const core = @import("core.zig");

const core_services_path = "/System/Library/Frameworks/CoreServices.framework/CoreServices";

/// Maximum cached spellings of the root path. `F_GETPATH`, the supplied path,
/// and `realPath` are the only sources.
const max_aliases = 4;

/// Event delivery latency. Ten milliseconds balances coalescing and wakeup
/// latency at large file counts.
const latency_seconds = 0.01;

const since_now: u64 = std.math.maxInt(u64);

const create_flag_no_defer: u32 = 0x0000_0002;
const create_flag_watch_root: u32 = 0x0000_0004;
const create_flag_file_events: u32 = 0x0000_0010;
const create_flags: u32 = create_flag_no_defer | create_flag_watch_root | create_flag_file_events;

const cf_string_encoding_utf8: c_uint = 0x0800_0100;

// Darwin fcntl constants. `std.c` does not export the Darwin values.
const f_setfd: c_int = 2;
const f_setfl: c_int = 4;
const fd_cloexec: c_int = 1;
const o_nonblock: c_int = 0x0004;
const f_getpath: c_int = 50;

/// Failures from stream setup and root path resolution.
pub const InitError = Io.Cancelable || Allocator.Error || error{
    /// The CoreServices framework or a required symbol did not load.
    CoreServicesUnavailable,
    /// `F_GETPATH` on the borrowed root descriptor failed.
    RootPathUnavailable,
    /// A dispatch queue, pipe, or descriptor option could not be created.
    SystemResources,
    /// The process or system descriptor table is full.
    SystemFdQuotaExceeded,
    /// FSEvents refused to create or start the stream.
    WatchLimitExceeded,
};

const CfAllocatorRef = ?*const anyopaque;
const CfArrayRef = *const anyopaque;
const CfStringRef = *const anyopaque;
const CfIndex = c_long;
const FsEventStreamRef = *const anyopaque;
const ConstFsEventStreamRef = *const anyopaque;
const FsEventStreamEventId = u64;
const FsEventStreamEventFlags = u32;

const FsEventStreamCallback = *const fn (
    stream: ConstFsEventStreamRef,
    info: ?*anyopaque,
    num_events: usize,
    event_paths: *anyopaque,
    event_flags: [*]const FsEventStreamEventFlags,
    event_ids: [*]const FsEventStreamEventId,
) callconv(.c) void;

const FsEventStreamContext = extern struct {
    version: CfIndex,
    info: ?*anyopaque,
    retain: ?*const fn (?*const anyopaque) callconv(.c) ?*const anyopaque,
    release: ?*const fn (?*const anyopaque) callconv(.c) void,
    copy_description: ?*const fn (?*const anyopaque) callconv(.c) ?*const anyopaque,
};

const Symbols = struct {
    FSEventStreamCreate: *const fn (
        allocator: CfAllocatorRef,
        callback: FsEventStreamCallback,
        context: ?*const FsEventStreamContext,
        paths_to_watch: CfArrayRef,
        since_when: FsEventStreamEventId,
        latency: f64,
        flags: u32,
    ) callconv(.c) ?FsEventStreamRef,
    FSEventStreamSetDispatchQueue: *const fn (
        stream: FsEventStreamRef,
        queue: dispatch.queue_t,
    ) callconv(.c) void,
    FSEventStreamStart: *const fn (stream: FsEventStreamRef) callconv(.c) bool,
    FSEventStreamStop: *const fn (stream: FsEventStreamRef) callconv(.c) void,
    FSEventStreamInvalidate: *const fn (stream: FsEventStreamRef) callconv(.c) void,
    FSEventStreamRelease: *const fn (stream: FsEventStreamRef) callconv(.c) void,
    CFRelease: *const fn (value: *const anyopaque) callconv(.c) void,
    CFArrayCreate: *const fn (
        allocator: CfAllocatorRef,
        values: [*]const CfStringRef,
        num_values: CfIndex,
        callbacks: ?*const anyopaque,
    ) callconv(.c) ?CfArrayRef,
    CFStringCreateWithCString: *const fn (
        allocator: CfAllocatorRef,
        c_str: [*:0]const u8,
        encoding: c_uint,
    ) callconv(.c) ?CfStringRef,
};

/// FSEvents event flags, low to high bit.
const EventFlags = packed struct(u32) {
    must_scan_sub_dirs: bool = false,
    user_dropped: bool = false,
    kernel_dropped: bool = false,
    event_ids_wrapped: bool = false,
    history_done: bool = false,
    root_changed: bool = false,
    mount: bool = false,
    unmount: bool = false,
    item_created: bool = false,
    item_removed: bool = false,
    item_inode_meta_mod: bool = false,
    item_renamed: bool = false,
    item_modified: bool = false,
    item_finder_info_mod: bool = false,
    item_change_owner: bool = false,
    item_xattr_mod: bool = false,
    item_is_file: bool = false,
    item_is_dir: bool = false,
    item_is_symlink: bool = false,
    own_event: bool = false,
    item_is_hardlink: bool = false,
    item_is_last_hardlink: bool = false,
    item_cloned: bool = false,
    reserved: u9 = 0,
};

/// A FSEvents backend bound to one borrowed root directory.
///
/// The value is movable; every pointer the callback can see lives in the heap
/// `State` referenced by `state`.
pub const Backend = struct {
    state: *State,

    /// Load CoreServices, start one recursive stream on the canonical root path,
    /// and return with delivery active. On error no resource remains owned.
    pub fn init(
        gpa: Allocator,
        io: Io,
        root: Io.Dir,
        path: [:0]const u8,
        options: core.Options,
    ) InitError!Backend {
        const state = try gpa.create(State);
        errdefer gpa.destroy(state);
        state.* = .{
            .gpa = gpa,
            .mutex = .init,
            .queue = try core.Queue.init(gpa, options),
            .pipe = .{ -1, -1 },
            .queue_handle = undefined,
            .context = undefined,
            .stream = null,
            .lib = undefined,
            .symbols = undefined,
            .alias_bufs = undefined,
            .alias_views = undefined,
            .alias_count = 0,
        };
        errdefer state.queue.deinit();
        errdefer state.freeAliases();

        var lib = std.DynLib.open(core_services_path) catch return error.CoreServicesUnavailable;
        errdefer lib.close();
        state.lib = lib;
        state.symbols = try loadSymbols(&state.lib);

        try collectAliases(state, io, root, path);

        const fds = try openWakePipe();
        state.pipe = fds;
        errdefer state.closePipe();

        const queue_handle = dispatch.queue_create("stdx.fswatch", .SERIAL()) orelse
            return error.SystemResources;
        errdefer queue_handle.as_object().release();
        state.queue_handle = queue_handle;

        const stream = try createStream(state);
        state.symbols.FSEventStreamSetDispatchQueue(stream, queue_handle);
        if (!state.symbols.FSEventStreamStart(stream)) {
            state.symbols.FSEventStreamInvalidate(stream);
            dispatch.sync_f(queue_handle, null, &drainQueueBarrier);
            state.symbols.FSEventStreamRelease(stream);
            return error.WatchLimitExceeded;
        }
        state.stream = stream;
        return .{ .state = state };
    }

    /// Stop native delivery, wait for an in-flight callback, and free state.
    pub fn deinit(self: *Backend) void {
        const state = self.state;
        if (state.stream) |stream| {
            state.symbols.FSEventStreamStop(stream);
            state.symbols.FSEventStreamInvalidate(stream);
            dispatch.sync_f(state.queue_handle, null, &drainQueueBarrier);
            state.symbols.FSEventStreamRelease(stream);
            state.stream = null;
        } else {
            dispatch.sync_f(state.queue_handle, null, &drainQueueBarrier);
        }
        state.queue_handle.as_object().release();
        state.closePipe();
        state.queue.deinit();
        state.freeAliases();
        state.lib.close();
        const gpa = state.gpa;
        gpa.destroy(state);
        self.* = undefined;
    }

    /// Drain the wake pipe and return the next batch, or null when empty.
    pub fn next(self: *Backend) !?core.Batch {
        const state = self.state;
        state.mutex.lock();
        defer state.mutex.unlock();
        const batch = state.queue.take();
        if (!state.queue.pending()) state.drainPipe();
        return batch;
    }

    /// Read end of the nonblocking wake pipe. The caller polls readability
    /// only and drains with `next` until it returns null.
    pub fn readinessFd(self: *Backend) posix.fd_t {
        return self.state.pipe[0];
    }
};

const State = struct {
    gpa: Allocator,
    mutex: sync.Mutex,
    queue: core.Queue,
    pipe: [2]posix.fd_t,
    queue_handle: dispatch.queue_t,
    context: FsEventStreamContext,
    stream: ?FsEventStreamRef,
    lib: std.DynLib,
    symbols: Symbols,
    alias_bufs: [max_aliases][:0]u8,
    alias_views: [max_aliases][]const u8,
    alias_count: u8,

    fn signal(self: *State) void {
        const byte: [1]u8 = .{1};
        while (true) {
            const rc = c.write(self.pipe[1], &byte, byte.len);
            if (rc >= 0) return;
            if (c.errno(rc) != .INTR) return;
        }
    }

    fn drainPipe(self: *State) void {
        var buffer: [64]u8 = undefined;
        while (true) {
            const rc = c.read(self.pipe[0], &buffer, buffer.len);
            if (rc > 0) continue;
            if (rc == 0) return;
            if (c.errno(rc) == .INTR) continue;
            return;
        }
    }

    fn closePipe(self: *State) void {
        closeDescriptors(self.pipe);
        self.pipe = .{ -1, -1 };
    }

    fn freeAliases(self: *State) void {
        for (0..self.alias_count) |index| {
            self.gpa.free(self.alias_bufs[index]);
        }
        self.alias_count = 0;
    }
};

fn loadSymbols(lib: *std.DynLib) InitError!Symbols {
    var symbols: Symbols = undefined;
    const info = @typeInfo(Symbols).@"struct";
    inline for (info.field_names, info.field_types) |name, FieldType| {
        @field(symbols, name) = lib.lookup(FieldType, name) orelse
            return error.CoreServicesUnavailable;
    }
    return symbols;
}

fn collectAliases(state: *State, io: Io, root: Io.Dir, path: [:0]const u8) InitError!void {
    var getpath_buffer: [posix.PATH_MAX]u8 = undefined;
    const rc = c.fcntl(root.handle, f_getpath, @as([*]u8, &getpath_buffer));
    if (rc != 0) return error.RootPathUnavailable;
    try addAlias(state, mem.sliceTo(&getpath_buffer, 0));
    try addAlias(state, path);
    var real_buffer: [posix.PATH_MAX]u8 = undefined;
    // `realPath` is only a mapping alias; F_GETPATH already anchors the root.
    const real_len = root.realPath(io, &real_buffer) catch |err| switch (err) {
        error.Canceled => return error.Canceled,
        else => 0,
    };
    if (real_len > 0) try addAlias(state, real_buffer[0..real_len]);
}

fn addAlias(state: *State, raw: []const u8) Allocator.Error!void {
    const normalized = trimTrailingSlash(raw);
    if (normalized.len == 0) return;
    const count: usize = state.alias_count;
    for (state.alias_views[0..count]) |existing| {
        if (mem.eql(u8, existing, normalized)) return;
    }
    if (count >= max_aliases) return;
    const owned = try state.gpa.dupeSentinel(u8, normalized, 0);
    state.alias_bufs[count] = owned;
    state.alias_views[count] = owned[0..owned.len];
    state.alias_count = @intCast(count + 1);
}

fn openWakePipe() InitError![2]posix.fd_t {
    var fds: [2]posix.fd_t = undefined;
    if (c.pipe(&fds) != 0) return error.SystemFdQuotaExceeded;
    errdefer closeDescriptors(fds);
    for (&fds) |fd| {
        if (c.fcntl(fd, f_setfd, @as(c_int, fd_cloexec)) != 0) return error.SystemResources;
        if (c.fcntl(fd, f_setfl, @as(c_int, o_nonblock)) != 0) return error.SystemResources;
    }
    return fds;
}

fn closeDescriptors(fds: [2]posix.fd_t) void {
    for (fds) |fd| {
        if (fd >= 0) _ = c.close(fd);
    }
}

fn createStream(state: *State) InitError!FsEventStreamRef {
    const watch_path = state.alias_bufs[0];
    const cf_string = state.symbols.CFStringCreateWithCString(
        null,
        watch_path.ptr,
        cf_string_encoding_utf8,
    ) orelse return error.SystemResources;
    defer state.symbols.CFRelease(cf_string);
    var values = [1]CfStringRef{cf_string};
    const cf_array = state.symbols.CFArrayCreate(null, &values, 1, null) orelse
        return error.SystemResources;
    defer state.symbols.CFRelease(cf_array);
    state.context = .{
        .version = 0,
        .info = @ptrCast(state),
        .retain = null,
        .release = null,
        .copy_description = null,
    };
    return state.symbols.FSEventStreamCreate(
        null,
        &eventCallback,
        &state.context,
        cf_array,
        since_now,
        latency_seconds,
        create_flags,
    ) orelse error.WatchLimitExceeded;
}

fn eventCallback(
    stream: ConstFsEventStreamRef,
    info: ?*anyopaque,
    num_events: usize,
    event_paths: *anyopaque,
    event_flags: [*]const FsEventStreamEventFlags,
    event_ids: [*]const FsEventStreamEventId,
) callconv(.c) void {
    _ = stream;
    _ = event_ids;
    const state: *State = @ptrCast(@alignCast(info orelse return));
    const paths: [*]const [*:0]const u8 = @ptrCast(@alignCast(event_paths));
    state.mutex.lock();
    defer state.mutex.unlock();
    const aliases = state.alias_views[0..state.alias_count];
    const was_pending = state.queue.pending();
    for (0..num_events) |index| {
        classifyEvent(&state.queue, aliases, mem.span(paths[index]), event_flags[index]);
    }
    if (!was_pending and state.queue.pending()) state.signal();
}

fn drainQueueBarrier(context: ?*anyopaque) callconv(.c) void {
    _ = context;
}

const HintKind = enum { path, subtree };

fn pushHint(queue: *core.Queue, relative: []const u8, kind: HintKind) void {
    if (relative.len == 0) {
        queue.push(.{ .path = "" });
        return;
    }
    switch (kind) {
        .path => queue.push(.{ .path = relative }),
        .subtree => queue.push(.{ .subtree = relative }),
    }
}

fn coversRoot(aliases: []const []const u8, path: []const u8) bool {
    for (aliases) |alias| {
        if (mem.eql(u8, path, alias)) return true;
        if (!mem.startsWith(u8, alias, path)) continue;
        if (alias.len == path.len) return true;
        if (path.len > 0 and path[path.len - 1] == '/') return true;
        if (alias[path.len] == '/') return true;
    }
    return false;
}

/// Translate one native event into hints or a loss. The caller holds the
/// state mutex. Loss flags take precedence over path classification because
/// their path is not trustworthy, including `/`.
fn classifyEvent(
    queue: *core.Queue,
    aliases: []const []const u8,
    raw_path: []const u8,
    raw_flags: u32,
) void {
    const flags: EventFlags = @bitCast(raw_flags);
    if (flags.root_changed) {
        queue.lose(.root_changed);
        return;
    }
    const path = trimTrailingSlash(raw_path);
    // Unmounting the watched root or an ancestor invalidates the binding even
    // when buffering loss flags arrive with the same event.
    if (flags.unmount and coversRoot(aliases, path)) {
        queue.lose(.root_changed);
        return;
    }
    // Kernel buffer loss, wrapped IDs, and mount/unmount coverage changes leave
    // recursive coverage unknown and outrank change-list loss.
    if (flags.kernel_dropped or flags.event_ids_wrapped or flags.mount or flags.unmount) {
        queue.lose(.rebuild);
        return;
    }
    // User-side event list loss keeps the recursive stream attached.
    if (flags.user_dropped) {
        queue.lose(.rescan);
        return;
    }
    if (flags.history_done) return;
    if (flags.must_scan_sub_dirs) {
        if (mapPath(aliases, path)) |relative| {
            pushHint(queue, relative, .subtree);
        } else {
            queue.lose(.rescan);
        }
        return;
    }
    const relative = mapPath(aliases, path) orelse {
        queue.lose(.rescan);
        return;
    };
    if (relative.len == 0) {
        if (flags.item_removed or flags.item_renamed) {
            queue.lose(.root_changed);
        } else if (!flags.item_created) {
            // sinceNow can replay the creation of the root itself. A rescan
            // here would discard the first child hint in that same callback.
            pushHint(queue, relative, .path);
        }
        return;
    }
    if (flags.item_is_dir and
        (flags.item_created or flags.item_removed or flags.item_renamed))
    {
        pushHint(queue, relative, .subtree);
        return;
    }
    pushHint(queue, relative, .path);
}

fn trimTrailingSlash(path: []const u8) []const u8 {
    var end = path.len;
    while (end > 1 and path[end - 1] == '/') end -= 1;
    return path[0..end];
}

/// Map an absolute event path to root-relative bytes with a component-boundary
/// check, so `/root` never matches `/root-other`.
fn mapRelative(path: []const u8, alias: []const u8) ?[]const u8 {
    if (mem.eql(u8, path, alias)) return "";
    if (!mem.startsWith(u8, path, alias)) return null;
    if (alias.len > 0 and alias[alias.len - 1] == '/') return path[alias.len..];
    if (path.len <= alias.len or path[alias.len] != '/') return null;
    return path[alias.len + 1 ..];
}

fn validRelative(relative: []const u8) bool {
    if (relative.len == 0) return false;
    var parts = mem.splitScalar(u8, relative, '/');
    while (parts.next()) |part| {
        if (part.len == 0) return false;
        if (mem.eql(u8, part, ".") or mem.eql(u8, part, "..")) return false;
    }
    return true;
}

fn mapPath(aliases: []const []const u8, path: []const u8) ?[]const u8 {
    for (aliases) |alias| {
        if (mapRelative(path, alias)) |relative| {
            if (relative.len == 0) return relative;
            if (validRelative(relative)) return relative;
            return null;
        }
    }
    return null;
}

test trimTrailingSlash {
    try testing.expectEqualStrings("/", trimTrailingSlash("/"));
    try testing.expectEqualStrings("/root", trimTrailingSlash("/root/"));
    try testing.expectEqualStrings("/root", trimTrailingSlash("/root///"));
    try testing.expectEqualStrings("", trimTrailingSlash(""));
}

test mapRelative {
    try testing.expectEqualStrings("a/b", mapRelative("/root/a/b", "/root").?);
    try testing.expectEqualStrings("", mapRelative("/root", "/root").?);
    try testing.expect(mapRelative("/root-other/a", "/root") == null);
    try testing.expect(mapRelative("/", "/root") == null);
    try testing.expectEqualStrings("etc", mapRelative("/etc", "/").?);
    try testing.expectEqualStrings("", mapRelative("/", "/").?);

    const aliases = [_][]const u8{ "/private/tmp/root", "/tmp/root" };
    try testing.expectEqualStrings("x", mapPath(aliases[0..], "/tmp/root/x").?);
    try testing.expectEqualStrings(
        "x",
        mapPath(aliases[0..], "/private/tmp/root/x").?,
    );
}

test classifyEvent {
    const cases = [_]struct {
        flags: u32,
        path: []const u8,
        expect: enum { path, subtree, rescan, rebuild, root_changed, ignored },
        relative: []const u8 = "",
    }{
        .{
            .flags = 0x100 | 0x10000,
            .path = "/root/dir/file",
            .expect = .path,
            .relative = "dir/file",
        },
        .{
            .flags = 0x100 | 0x10000,
            .path = "/tmp/root/dir/file",
            .expect = .path,
            .relative = "dir/file",
        },
        .{
            .flags = 0x800 | 0x20000,
            .path = "/root/renamed",
            .expect = .subtree,
            .relative = "renamed",
        },
        .{ .flags = 0x1, .path = "/root/sub", .expect = .subtree, .relative = "sub" },
        .{ .flags = 0x1, .path = "/", .expect = .rescan },
        .{ .flags = 0x2, .path = "/", .expect = .rescan },
        .{ .flags = 0x4, .path = "/", .expect = .rebuild },
        .{ .flags = 0x2 | 0x4, .path = "/", .expect = .rebuild },
        .{ .flags = 0x8, .path = "/", .expect = .rebuild },
        .{ .flags = 0x20, .path = "/root", .expect = .root_changed },
        .{ .flags = 0x100 | 0x8000 | 0x20000, .path = "/root", .expect = .ignored },
        .{ .flags = 0x10, .path = "/", .expect = .ignored },
        .{ .flags = 0x40, .path = "/root/mnt", .expect = .rebuild },
        .{ .flags = 0x80, .path = "/root/mnt", .expect = .rebuild },
        .{ .flags = 0x80, .path = "/root", .expect = .root_changed },
        .{ .flags = 0x80, .path = "/", .expect = .root_changed },
        .{ .flags = 0x200 | 0x20000, .path = "/root/sub", .expect = .subtree, .relative = "sub" },
        .{ .flags = 0x100 | 0x10000, .path = "/root-other/file", .expect = .rescan },
        .{ .flags = 0x1000, .path = "/root", .expect = .rescan },
        .{ .flags = 0x200 | 0x20000, .path = "/root", .expect = .root_changed },
        .{ .flags = 0x800 | 0x20000, .path = "/root", .expect = .root_changed },
        .{ .flags = 0x100 | 0x1000, .path = "/elsewhere/file", .expect = .rescan },
        .{
            .flags = 0x100 | 0x20000,
            .path = "/root/newdir",
            .expect = .subtree,
            .relative = "newdir",
        },
        .{
            .flags = 0x200 | 0x20000,
            .path = "/root/olddir",
            .expect = .subtree,
            .relative = "olddir",
        },
        .{ .flags = 0x1000, .path = "/root/a/../b", .expect = .rescan },
        .{ .flags = 0x1000, .path = "/root/./b", .expect = .rescan },
        .{ .flags = 0x1000, .path = "/root//b", .expect = .rescan },
        .{ .flags = 0x1000, .path = "/root/../root/b", .expect = .rescan },
        .{ .flags = 0x40 | 0x2, .path = "/root/mnt", .expect = .rebuild },
        .{ .flags = 0x80 | 0x2, .path = "/root", .expect = .root_changed },
        .{ .flags = 0x80 | 0x2, .path = "/root/mnt", .expect = .rebuild },
        .{ .flags = 0x80, .path = "/private/tmp", .expect = .root_changed },
        .{ .flags = 0x2 | 0x10, .path = "/", .expect = .rescan },
        .{ .flags = 0x4 | 0x10, .path = "/", .expect = .rebuild },
        .{ .flags = 0x20 | 0x4, .path = "/", .expect = .root_changed },
        .{ .flags = 0x100 | 0x10000, .path = "/root/dir/", .expect = .path, .relative = "dir" },
    };
    const aliases = [_][]const u8{ "/root", "/tmp/root", "/private/tmp/root" };
    for (cases) |case| {
        var queue: core.Queue = try .init(testing.allocator, .{
            .max_dirs = 8,
            .max_changes = 8,
            .max_bytes = 128,
        });
        defer queue.deinit();
        classifyEvent(&queue, aliases[0..], case.path, case.flags);
        if (case.expect == .ignored) {
            try testing.expect(queue.take() == null);
            continue;
        }
        const batch = queue.take() orelse return error.TestUnexpectedNull;
        switch (case.expect) {
            .path, .subtree => {
                const changes = switch (batch) {
                    .changes => |changes| changes,
                    else => return error.TestUnexpectedBatch,
                };
                try testing.expectEqual(@as(usize, 1), changes.len);
                switch (case.expect) {
                    .path => try testing.expectEqualStrings(case.relative, changes[0].path),
                    .subtree => try testing.expectEqualStrings(case.relative, changes[0].subtree),
                    else => unreachable,
                }
            },
            .rescan => try testing.expectEqual(core.Batch.rescan, std.meta.activeTag(batch)),
            .rebuild => try testing.expectEqual(core.Batch.rebuild, std.meta.activeTag(batch)),
            .root_changed => try testing.expectEqual(
                core.Batch.root_changed,
                std.meta.activeTag(batch),
            ),
            .ignored => unreachable,
        }
    }

    var queue: core.Queue = try .init(testing.allocator, .{
        .max_dirs = 8,
        .max_changes = 8,
        .max_bytes = 128,
    });
    defer queue.deinit();
    // Replay the two records in an immediate post-start callback.
    classifyEvent(&queue, aliases[0..], "/root", 0x28100);
    classifyEvent(&queue, aliases[0..], "/root/written.txt", 0x19100);
    const initial = queue.take() orelse return error.TestUnexpectedNull;
    try testing.expect(initial == .changes);
    try testing.expectEqualStrings("written.txt", initial.changes[0].path);

    classifyEvent(&queue, aliases[0..], "/root/a", 0x100 | 0x10000);
    classifyEvent(&queue, aliases[0..], "/", 0x2);
    switch (queue.take() orelse return error.TestUnexpectedNull) {
        .rescan => {},
        else => return error.TestUnexpectedBatch,
    }
    classifyEvent(&queue, aliases[0..], "/root/b", 0x1000);
    const held = queue.take() orelse return error.TestUnexpectedNull;
    const held_changes = switch (held) {
        .changes => |changes| changes,
        else => return error.TestUnexpectedBatch,
    };
    classifyEvent(&queue, aliases[0..], "/", 0x4);
    classifyEvent(&queue, aliases[0..], "/", 0x2);
    try testing.expectEqualStrings("b", held_changes[0].path);
    switch (queue.take() orelse return error.TestUnexpectedNull) {
        .rebuild => {},
        else => return error.TestUnexpectedBatch,
    }
    classifyEvent(&queue, aliases[0..], "/root/c", 0x1000);
    switch (queue.take() orelse return error.TestUnexpectedNull) {
        .rebuild => {},
        else => return error.TestUnexpectedBatch,
    }
}

test Backend {
    if (builtin.os.tag != .macos) return error.SkipZigTest;
    if (builtin.os.tag == .macos) try testBackendNative();
}

fn testBackendNative() !void {
    const io = testing.io;
    const gpa = testing.allocator;
    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    var path_buffer: [Io.Dir.max_path_bytes]u8 = undefined;
    const path_len = try tmp.dir.realPath(io, &path_buffer);
    const path = try gpa.dupeSentinel(u8, path_buffer[0..path_len], 0);
    defer gpa.free(path);
    var backend: Backend = try .init(gpa, io, tmp.dir, path, core.Options.default);
    defer backend.deinit();

    try tmp.dir.writeFile(io, .{ .sub_path = "written.txt", .data = "x" });
    var fd = [_]posix.pollfd{.{
        .fd = backend.readinessFd(),
        .events = posix.POLL.IN,
        .revents = 0,
    }};
    const start: Io.Timestamp = .now(io, .awake);
    var found = false;
    while (!found) {
        const elapsed = start.durationTo(Io.Timestamp.now(io, .awake));
        if (elapsed.nanoseconds > 10 * std.time.ns_per_s) return error.TestTimeout;
        _ = try posix.poll(&fd, 50);
        while (try backend.next()) |batch| {
            switch (batch) {
                .changes => |changes| {
                    for (changes) |change| {
                        const name = switch (change) {
                            .path => |value| value,
                            .subtree => |value| value,
                        };
                        if (mem.eql(u8, name, "written.txt")) found = true;
                    }
                },
                else => return error.TestUnexpectedBatch,
            }
        }
    }
}
