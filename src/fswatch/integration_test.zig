//! Black-box integration tests for the public `fswatch.Watcher` contract.
//!
//! Every test drives a real fixture through the same protocol an adopter
//! uses: start the watcher, scan, reconcile returned batches against the
//! filesystem, and compare the replica with an independent disk scan. No test
//! sleeps on a fixed timer; readiness comes from the pollable descriptor and
//! every wait has a monotonic deadline.

const std = @import("std");
const debug = std.debug;
const Io = std.Io;
const mem = std.mem;
const Allocator = mem.Allocator;
const posix = std.posix;
const testing = std.testing;
const builtin = @import("builtin");

const fswatch = @import("../fswatch.zig");

const max_file_bytes = 1 << 20;
const watch_deadline_ms = 10_000;
const overflow_deadline_ms = 60_000;
const teardown_iterations = 20;
const teardown_write_cap = 100_000;

const Kind = enum { directory, file };

const Entry = struct {
    kind: Kind,
    bytes: []u8,
};

const Model = struct {
    gpa: Allocator,
    entries: std.StringHashMapUnmanaged(Entry),

    fn init(gpa: Allocator) Model {
        return .{ .gpa = gpa, .entries = .empty };
    }

    fn deinit(self: *Model) void {
        var it = self.entries.iterator();
        while (it.next()) |kv| {
            self.gpa.free(kv.key_ptr.*);
            self.gpa.free(kv.value_ptr.bytes);
        }
        self.entries.deinit(self.gpa);
        self.* = undefined;
    }

    fn clear(self: *Model) void {
        var it = self.entries.iterator();
        while (it.next()) |kv| {
            self.gpa.free(kv.key_ptr.*);
            self.gpa.free(kv.value_ptr.bytes);
        }
        self.entries.clearRetainingCapacity();
    }

    fn put(self: *Model, rel: []const u8, kind: Kind, bytes: []const u8) !void {
        if (self.entries.fetchRemove(rel)) |old| {
            self.gpa.free(old.key);
            self.gpa.free(old.value.bytes);
        }
        const key = try self.gpa.dupe(u8, rel);
        errdefer self.gpa.free(key);
        const value_bytes = if (kind == .file)
            try self.gpa.dupe(u8, bytes)
        else
            try self.gpa.alloc(u8, 0);
        errdefer self.gpa.free(value_bytes);
        try self.entries.put(self.gpa, key, .{ .kind = kind, .bytes = value_bytes });
    }

    fn removePrefix(self: *Model, prefix: []const u8) !void {
        var doomed: std.ArrayList([]const u8) = .empty;
        defer doomed.deinit(self.gpa);
        var it = self.entries.iterator();
        while (it.next()) |kv| {
            const key = kv.key_ptr.*;
            const exact = mem.eql(u8, key, prefix);
            const child = key.len > prefix.len and
                mem.startsWith(u8, key, prefix) and
                key[prefix.len] == '/';
            if (exact or child) try doomed.append(self.gpa, key);
        }
        for (doomed.items) |key| {
            const old = self.entries.fetchRemove(key).?;
            self.gpa.free(old.key);
            self.gpa.free(old.value.bytes);
        }
    }

    fn equal(a: *const Model, b: *const Model) bool {
        if (a.entries.count() != b.entries.count()) return false;
        var it = a.entries.iterator();
        while (it.next()) |kv| {
            const other = b.entries.get(kv.key_ptr.*) orelse return false;
            if (kv.value_ptr.kind != other.kind) return false;
            if (kv.value_ptr.kind == .file and
                !mem.eql(u8, kv.value_ptr.bytes, other.bytes)) return false;
        }
        return true;
    }
};

fn expectModelsEqual(expected: *const Model, actual: *const Model) !void {
    var expected_it = expected.entries.iterator();
    while (expected_it.next()) |kv| {
        const other = actual.entries.get(kv.key_ptr.*) orelse {
            debug.print("fswatch test: missing path '{s}'\n", .{kv.key_ptr.*});
            return error.TestUnexpectedResult;
        };
        if (kv.value_ptr.kind != other.kind) {
            debug.print("fswatch test: kind mismatch for '{s}'\n", .{kv.key_ptr.*});
            return error.TestUnexpectedResult;
        }
        if (kv.value_ptr.kind == .file and
            !mem.eql(u8, kv.value_ptr.bytes, other.bytes))
        {
            debug.print("fswatch '{s}' expected '{s}', found '{s}'\n", .{
                kv.key_ptr.*,
                kv.value_ptr.bytes,
                other.bytes,
            });
            return error.TestUnexpectedResult;
        }
    }
    var actual_it = actual.entries.iterator();
    while (actual_it.next()) |kv| {
        if (expected.entries.get(kv.key_ptr.*) == null) {
            debug.print("fswatch test: unexpected path '{s}'\n", .{kv.key_ptr.*});
            return error.TestUnexpectedResult;
        }
    }
}

const HookFn = *const fn (ctx: *anyopaque) anyerror!void;

const HookState = enum { armed, fired };

const ScanPlan = struct {
    hook_path: ?[]const u8,
    hook: ?HookFn,
    hook_ctx: ?*anyopaque,
    state: HookState,

    const none: ScanPlan = .{
        .hook_path = null,
        .hook = null,
        .hook_ctx = null,
        .state = .armed,
    };

    fn maybeFire(plan: *ScanPlan, rel: []const u8) !void {
        if (plan.state == .fired) return;
        const target = plan.hook_path orelse return;
        if (!mem.eql(u8, target, rel)) return;
        const callback = plan.hook orelse return;
        plan.state = .fired;
        try callback(plan.hook_ctx.?);
    }
};

fn scanDir(
    gpa: Allocator,
    io: Io,
    model: *Model,
    dir: Io.Dir,
    prefix: []const u8,
    plan: *ScanPlan,
) !void {
    var walker = try dir.walk(gpa);
    defer walker.deinit();
    while (try walker.next(io)) |entry| {
        var joined: ?[]u8 = null;
        defer if (joined) |path| gpa.free(path);
        const rel: []const u8 = if (prefix.len == 0) entry.path else blk: {
            const path = try mem.concat(gpa, u8, &.{ prefix, "/", entry.path });
            joined = path;
            break :blk path;
        };
        switch (entry.kind) {
            .directory => try model.put(rel, .directory, &.{}),
            .file => {
                const bytes = try entry.dir.readFileAlloc(
                    io,
                    entry.basename,
                    gpa,
                    .limited(max_file_bytes),
                );
                defer gpa.free(bytes);
                try model.put(rel, .file, bytes);
            },
            else => continue,
        }
        try plan.maybeFire(rel);
    }
}

fn scanTree(
    gpa: Allocator,
    io: Io,
    root: []const u8,
    model: *Model,
    plan: *ScanPlan,
) !void {
    model.clear();
    var dir: Io.Dir = try .openDirAbsolute(io, root, .{ .iterate = true });
    defer dir.close(io);
    try scanDir(gpa, io, model, dir, "", plan);
}

fn scanModel(gpa: Allocator, io: Io, root: []const u8) !Model {
    var model: Model = .init(gpa);
    errdefer model.deinit();
    var plan = ScanPlan.none;
    try scanTree(gpa, io, root, &model, &plan);
    return model;
}

const Deadline = struct {
    at: Io.Timestamp,

    fn start(io: Io, duration_ms: i64) Deadline {
        const now: Io.Timestamp = .now(io, .awake);
        return .{ .at = now.addDuration(Io.Duration.fromMilliseconds(duration_ms)) };
    }

    fn remainingMillis(self: Deadline, io: Io) ?i32 {
        const now: Io.Timestamp = .now(io, .awake);
        const remaining = now.durationTo(self.at).nanoseconds;
        if (remaining <= 0) return null;
        const millis = @divFloor(remaining + std.time.ns_per_ms - 1, std.time.ns_per_ms);
        return @intCast(@min(millis, std.math.maxInt(i32)));
    }
};

fn waitReadable(io: Io, fd: posix.fd_t, deadline: Deadline) !void {
    const timeout = deadline.remainingMillis(io) orelse return error.TestTimeout;
    var fds = [_]posix.pollfd{.{
        .fd = fd,
        .events = posix.POLL.IN,
        .revents = 0,
    }};
    _ = try posix.poll(&fds, timeout);
}

const Outcome = enum { ok, root_changed };

const DriverState = enum { live, unarmed, terminal };

const Driver = struct {
    gpa: Allocator,
    io: Io,
    root: [:0]const u8,
    options: fswatch.Options,
    watcher: fswatch.Watcher,
    model: Model,
    state: DriverState,

    fn start(
        gpa: Allocator,
        io: Io,
        root: [:0]const u8,
        options: fswatch.Options,
    ) !Driver {
        var watcher: fswatch.Watcher = try .init(gpa, io, root, options);
        errdefer watcher.deinit();
        var model: Model = .init(gpa);
        errdefer model.deinit();
        var plan = ScanPlan.none;
        try scanTree(gpa, io, root, &model, &plan);
        return .{
            .gpa = gpa,
            .io = io,
            .root = root,
            .options = options,
            .watcher = watcher,
            .model = model,
            .state = .live,
        };
    }

    fn deinit(self: *Driver) void {
        if (self.state != .unarmed) self.watcher.deinit();
        self.model.deinit();
        self.* = undefined;
    }

    fn scanFull(self: *Driver, plan: *ScanPlan) !void {
        try scanTree(self.gpa, self.io, self.root, &self.model, plan);
    }

    fn rearm(self: *Driver) !void {
        self.watcher.deinit();
        self.state = .unarmed;
        self.watcher = try .init(self.gpa, self.io, self.root, self.options);
        self.state = .live;
    }

    fn pull(self: *Driver) !?fswatch.Batch {
        if (self.state != .live) return error.TestWatcherTerminal;
        const batch = try self.watcher.next();
        return batch;
    }

    fn refreshPath(self: *Driver, rel: []const u8, plan: *ScanPlan) !void {
        if (rel.len == 0) return self.scanFull(plan);
        var root: Io.Dir = try .openDirAbsolute(self.io, self.root, .{ .iterate = true });
        defer root.close(self.io);
        const stat = root.statFile(self.io, rel, .{}) catch |err| switch (err) {
            error.FileNotFound, error.NotDir => {
                try self.model.removePrefix(rel);
                return;
            },
            else => return err,
        };
        switch (stat.kind) {
            .directory => {
                try self.model.removePrefix(rel);
                try self.model.put(rel, .directory, &.{});
                var sub = root.openDir(
                    self.io,
                    rel,
                    .{ .iterate = true },
                ) catch |err| switch (err) {
                    error.FileNotFound, error.NotDir => return,
                    else => return err,
                };
                defer sub.close(self.io);
                try scanDir(self.gpa, self.io, &self.model, sub, rel, plan);
            },
            .file => {
                try self.model.removePrefix(rel);
                const bytes = try root.readFileAlloc(
                    self.io,
                    rel,
                    self.gpa,
                    .limited(max_file_bytes),
                );
                defer self.gpa.free(bytes);
                try self.model.put(rel, .file, bytes);
                try plan.maybeFire(rel);
            },
            else => try self.model.removePrefix(rel),
        }
    }

    fn reconcile(self: *Driver, batch: fswatch.Batch, plan: *ScanPlan) !Outcome {
        switch (batch) {
            .changes => |changes| {
                for (changes) |change| {
                    const rel = switch (change) {
                        .path => |path| path,
                        .subtree => |subtree| subtree,
                    };
                    try self.refreshPath(rel, plan);
                }
                return .ok;
            },
            .rescan => {
                try self.scanFull(plan);
                return .ok;
            },
            .rebuild => {
                try self.rearm();
                try self.scanFull(plan);
                return .ok;
            },
            .root_changed => {
                self.state = .terminal;
                return .root_changed;
            },
        }
    }

    fn drain(self: *Driver, plan: *ScanPlan) !?Outcome {
        while (try self.pull()) |batch| {
            const outcome = try self.reconcile(batch, plan);
            if (outcome == .root_changed) return outcome;
        }
        return null;
    }

    fn isConverged(self: *Driver) !bool {
        var expected = try scanModel(self.gpa, self.io, self.root);
        defer expected.deinit();
        return expected.equal(&self.model);
    }

    fn expectConverged(self: *Driver) !void {
        var expected = try scanModel(self.gpa, self.io, self.root);
        defer expected.deinit();
        try expectModelsEqual(&expected, &self.model);
    }

    fn pump(self: *Driver, plan: *ScanPlan, deadline_ms: i64) !Outcome {
        const deadline: Deadline = .start(self.io, deadline_ms);
        while (true) {
            if (try self.drain(plan)) |outcome| return outcome;
            if (try self.isConverged()) return .ok;
            const timeout = deadline.remainingMillis(self.io) orelse {
                try self.expectConverged();
                return error.TestTimeout;
            };
            var fds = [_]posix.pollfd{.{
                .fd = self.watcher.readinessFd(),
                .events = posix.POLL.IN,
                .revents = 0,
            }};
            _ = try posix.poll(&fds, timeout);
        }
    }

    fn waitChangesBatch(self: *Driver) !fswatch.Batch {
        const deadline: Deadline = .start(self.io, watch_deadline_ms);
        while (true) {
            if (try self.pull()) |batch| {
                switch (batch) {
                    .changes => |changes| if (changes.len != 0) return batch,
                    .rescan, .rebuild => {
                        var plan = ScanPlan.none;
                        if (try self.reconcile(batch, &plan) == .root_changed) {
                            return error.TestUnexpectedResult;
                        }
                    },
                    .root_changed => return error.TestUnexpectedResult,
                }
                continue;
            }
            try waitReadable(self.io, self.watcher.readinessFd(), deadline);
        }
    }
};

fn expectRootChanged(driver: *Driver) !void {
    const deadline: Deadline = .start(driver.io, watch_deadline_ms);
    while (true) {
        if (try driver.pull()) |batch| {
            switch (batch) {
                .root_changed => {
                    driver.state = .terminal;
                    return;
                },
                .changes, .rescan, .rebuild => {
                    debug.print(
                        "fswatch test: expected root_changed, got {s}\n",
                        .{@tagName(std.meta.activeTag(batch))},
                    );
                    return error.TestUnexpectedResult;
                },
            }
        }
        try waitReadable(driver.io, driver.watcher.readinessFd(), deadline);
    }
}

fn awaitLoss(driver: *Driver, deadline_ms: i64) !fswatch.Batch {
    const deadline: Deadline = .start(driver.io, deadline_ms);
    while (true) {
        while (try driver.pull()) |batch| {
            switch (batch) {
                .rescan, .rebuild => return batch,
                .changes => {
                    var plan = ScanPlan.none;
                    if (try driver.reconcile(batch, &plan) == .root_changed) {
                        return error.TestUnexpectedResult;
                    }
                },
                .root_changed => return error.TestUnexpectedResult,
            }
        }
        try waitReadable(driver.io, driver.watcher.readinessFd(), deadline);
    }
}

fn awaitRebuild(driver: *Driver, deadline_ms: i64) !fswatch.Batch {
    const deadline: Deadline = .start(driver.io, deadline_ms);
    while (true) {
        while (try driver.pull()) |batch| {
            switch (batch) {
                .rebuild => return batch,
                .changes, .rescan => {
                    var plan = ScanPlan.none;
                    if (try driver.reconcile(batch, &plan) == .root_changed) {
                        return error.TestUnexpectedResult;
                    }
                },
                .root_changed => return error.TestUnexpectedResult,
            }
        }
        try waitReadable(driver.io, driver.watcher.readinessFd(), deadline);
    }
}

const Fixture = struct {
    gpa: Allocator,
    io: Io,
    tmp: testing.TmpDir,
    root_abs: [:0]u8,

    fn init(gpa: Allocator, io: Io, root_sub_path: []const u8) !Fixture {
        var tmp = testing.tmpDir(.{});
        errdefer tmp.cleanup();
        try tmp.dir.createDirPath(io, root_sub_path);
        var buf: [Io.Dir.max_path_bytes]u8 = undefined;
        const len = try tmp.dir.realPathFile(io, root_sub_path, &buf);
        const root_abs = try gpa.dupeSentinel(u8, buf[0..len], 0);
        return .{ .gpa = gpa, .io = io, .tmp = tmp, .root_abs = root_abs };
    }

    fn deinit(self: *Fixture) void {
        self.gpa.free(self.root_abs);
        self.tmp.cleanup();
        self.* = undefined;
    }

    fn pathAlloc(self: *Fixture, sub_path: []const u8) ![:0]u8 {
        var buf: [Io.Dir.max_path_bytes]u8 = undefined;
        const len = try self.tmp.dir.realPath(self.io, &buf);
        return self.gpa.printSentinel("{s}/{s}", .{ buf[0..len], sub_path }, 0);
    }

    fn write(self: *Fixture, sub_path: []const u8, data: []const u8) !void {
        try self.tmp.dir.writeFile(self.io, .{ .sub_path = sub_path, .data = data });
    }
};

fn writeBurst(fx: *Fixture, prefix: []const u8, count: u32) !void {
    var name_buf: [96]u8 = undefined;
    var i: u32 = 0;
    while (i < count) : (i += 1) {
        const rel = try mem.print(&name_buf, "{s}_{d}.txt", .{ prefix, i });
        try fx.write(rel, "x");
    }
}

const RaceHook = struct {
    fx: *Fixture,

    fn fire(ctx: *anyopaque) anyerror!void {
        const self: *RaceHook = @ptrCast(@alignCast(ctx));
        try self.fx.write("root/moved/sub/file.txt", "v2");
        try self.fx.write("root/moved/sub/after.txt", "after");
    }
};

const BurstHook = struct {
    fx: *Fixture,
    prefix: []const u8,
    count: u32,
    calls: usize,

    fn fire(ctx: *anyopaque) anyerror!void {
        const self: *BurstHook = @ptrCast(@alignCast(ctx));
        self.calls += 1;
        try writeBurst(self.fx, self.prefix, self.count);
    }
};

const ActiveWriter = struct {
    io: Io,
    dir: Io.Dir,
    sub_path: []const u8,

    fn run(self: *ActiveWriter) !void {
        var count: u32 = 0;
        while (count < teardown_write_cap) : (count += 1) {
            try self.dir.writeFile(self.io, .{
                .sub_path = self.sub_path,
                .data = "x",
            });
        }
    }
};

fn teardownUnderWrites(fx: *Fixture, sub_path: []const u8) !void {
    const io = fx.io;
    var writer: ActiveWriter = .{
        .io = io,
        .dir = fx.tmp.dir,
        .sub_path = sub_path,
    };
    var future = io.concurrent(ActiveWriter.run, .{&writer}) catch |err| switch (err) {
        error.ConcurrencyUnavailable => return error.SkipZigTest,
    };
    defer future.cancel(io) catch {};

    {
        var watcher: fswatch.Watcher = try .init(fx.gpa, io, fx.root_abs, .default);
        defer watcher.deinit();
        try waitReadable(io, watcher.readinessFd(), Deadline.start(io, watch_deadline_ms));
    }

    future.cancel(io) catch |err| switch (err) {
        error.Canceled => {},
        else => return err,
    };
}

const OverflowHook = struct {
    fx: *Fixture,
    cycles: u32,
    calls: usize,

    fn fire(ctx: *anyopaque) anyerror!void {
        const self: *OverflowHook = @ptrCast(@alignCast(ctx));
        self.calls += 1;
        try churnQueue(self.fx, self.cycles);
        try self.fx.tmp.dir.createDirPath(self.fx.io, "root/hidden2");
        try self.fx.write("root/hidden2/inside.txt", "v1");
    }
};

fn churnQueue(fx: *Fixture, cycles: u32) !void {
    var i: u32 = 0;
    while (i < cycles) : (i += 1) {
        try fx.write("root/churn.tmp", "x");
        try fx.tmp.dir.deleteFile(fx.io, "root/churn.tmp");
    }
}

fn readQueuedEventsLimit(gpa: Allocator, io: Io) u32 {
    const bytes = Io.Dir.cwd().readFileAlloc(
        io,
        "/proc/sys/fs/inotify/max_queued_events",
        gpa,
        .limited(64),
    ) catch return 16_384;
    defer gpa.free(bytes);
    const trimmed = mem.trim(u8, bytes, " \t\r\n");
    return std.fmt.parseInt(u32, trimmed, 10) catch 16_384;
}

test "snapshot oracle detects a missing refresh" {
    const gpa = testing.allocator;
    const io = testing.io;
    var fx: Fixture = try .init(gpa, io, "root");
    defer fx.deinit();
    try fx.write("root/a.txt", "one");

    var model = try scanModel(gpa, io, fx.root_abs);
    defer model.deinit();

    try fx.write("root/a.txt", "two");
    var expected = try scanModel(gpa, io, fx.root_abs);
    defer expected.deinit();
    try testing.expect(!expected.equal(&model));

    var plan = ScanPlan.none;
    try scanTree(gpa, io, fx.root_abs, &model, &plan);
    try testing.expect(expected.equal(&model));
}

test "file create change and delete converge" {
    const gpa = testing.allocator;
    const io = testing.io;
    var fx: Fixture = try .init(gpa, io, "root");
    defer fx.deinit();
    try fx.write("root/modify.txt", "one");
    try fx.write("root/delete.txt", "gone");

    var driver: Driver = try .start(gpa, io, fx.root_abs, fswatch.Options.default);
    defer driver.deinit();
    var plan = ScanPlan.none;

    try fx.write("root/modify.txt", "two");
    try fx.write("root/added.txt", "added");
    try fx.tmp.dir.deleteFile(io, "root/delete.txt");

    try testing.expectEqual(Outcome.ok, try driver.pump(&plan, watch_deadline_ms));
    try driver.expectConverged();
    const modified = driver.model.entries.get("modify.txt") orelse
        return error.TestUnexpectedResult;
    try testing.expectEqualStrings("two", modified.bytes);
    const added = driver.model.entries.get("added.txt") orelse
        return error.TestUnexpectedResult;
    try testing.expectEqualStrings("added", added.bytes);
    try testing.expect(driver.model.entries.get("delete.txt") == null);
}

test "subtree move race during recovery scan converges" {
    const gpa = testing.allocator;
    const io = testing.io;
    var fx: Fixture = try .init(gpa, io, "root");
    defer fx.deinit();
    try fx.tmp.dir.createDirPath(io, "staging/moved/sub");
    try fx.write("staging/moved/sub/file.txt", "v1");
    try fx.write("staging/moved/top.txt", "top");

    var driver: Driver = try .start(gpa, io, fx.root_abs, fswatch.Options.default);
    defer driver.deinit();

    var hook: RaceHook = .{ .fx = &fx };
    var plan: ScanPlan = .{
        .hook_path = "moved/sub/file.txt",
        .hook = RaceHook.fire,
        .hook_ctx = &hook,
        .state = .armed,
    };
    try fx.tmp.dir.rename("staging/moved", fx.tmp.dir, "root/moved", io);
    try testing.expectEqual(Outcome.ok, try driver.pump(&plan, watch_deadline_ms));
    try testing.expectEqual(HookState.fired, plan.state);
    try driver.expectConverged();

    const raced = driver.model.entries.get("moved/sub/file.txt") orelse
        return error.TestUnexpectedResult;
    try testing.expectEqualStrings("v2", raced.bytes);
    try testing.expect(driver.model.entries.get("moved/sub/after.txt") != null);
}

test "borrowed batch stays valid until the next call" {
    const gpa = testing.allocator;
    const io = testing.io;
    var fx: Fixture = try .init(gpa, io, "root");
    defer fx.deinit();
    try fx.write("root/a.txt", "v1");

    var driver: Driver = try .start(gpa, io, fx.root_abs, fswatch.Options.default);
    defer driver.deinit();

    try fx.write("root/a.txt", "v2");
    try fx.write("root/b.txt", "v2");
    const batch = try driver.waitChangesBatch();
    const changes = switch (batch) {
        .changes => |value| value,
        else => return error.TestUnexpectedResult,
    };
    try testing.expect(changes.len != 0);
    const held_slice = switch (changes[0]) {
        .path => |path| path,
        .subtree => |subtree| subtree,
    };
    const held = try gpa.dupe(u8, held_slice);
    defer gpa.free(held);
    const original_count = changes.len;

    try fx.write("root/c.txt", "while-held");
    try testing.expectEqualStrings(held, held_slice);
    const still_changes = switch (batch) {
        .changes => |value| value,
        else => return error.TestUnexpectedResult,
    };
    try testing.expectEqual(original_count, still_changes.len);

    var plan = ScanPlan.none;
    try testing.expectEqual(Outcome.ok, try driver.reconcile(batch, &plan));
    try testing.expectEqual(Outcome.ok, try driver.pump(&plan, watch_deadline_ms));
    try driver.expectConverged();
    try testing.expect(driver.model.entries.get("c.txt") != null);
}

test "stalled consumer loses hints and keeps a second loss pending" {
    const gpa = testing.allocator;
    const io = testing.io;
    var fx: Fixture = try .init(gpa, io, "root");
    defer fx.deinit();
    try fx.write("root/keep.txt", "keep");

    var options = fswatch.Options.default;
    // Force loss independently of callback grouping. Each burst path is
    // longer than the byte budget, even in a one-record batch.
    options.max_bytes = 32;
    var driver: Driver = try .start(gpa, io, fx.root_abs, options);
    defer driver.deinit();

    try fx.write("root/first.txt", "first");
    const held = try driver.waitChangesBatch();
    try writeBurst(&fx, "root/a-name-that-exceeds-the-first-batch-capacity", 1);

    var plan = ScanPlan.none;
    try testing.expectEqual(Outcome.ok, try driver.reconcile(held, &plan));
    const loss = try awaitLoss(&driver, watch_deadline_ms);

    var hook: BurstHook = .{
        .fx = &fx,
        .prefix = "root/a-name-that-exceeds-the-second-batch-capacity",
        .count = 1,
        .calls = 0,
    };
    var scan_plan: ScanPlan = .{
        .hook_path = "keep.txt",
        .hook = BurstHook.fire,
        .hook_ctx = &hook,
        .state = .armed,
    };
    try testing.expectEqual(Outcome.ok, try driver.reconcile(loss, &scan_plan));
    try testing.expectEqual(@as(usize, 1), hook.calls);

    const second = try awaitLoss(&driver, watch_deadline_ms);
    try testing.expectEqual(Outcome.ok, try driver.reconcile(second, &plan));
    try testing.expectEqual(Outcome.ok, try driver.pump(&plan, watch_deadline_ms));
    try driver.expectConverged();
}

test "root replacement is terminal" {
    const gpa = testing.allocator;
    const io = testing.io;
    var fx: Fixture = try .init(gpa, io, "root");
    defer fx.deinit();
    try fx.write("root/a.txt", "v1");
    try fx.tmp.dir.createDirPath(io, "root/sub");
    try fx.write("root/sub/b.txt", "v1");

    var driver: Driver = try .start(gpa, io, fx.root_abs, fswatch.Options.default);
    defer driver.deinit();
    var baseline = try scanModel(gpa, io, fx.root_abs);
    defer baseline.deinit();

    try fx.tmp.dir.rename("root", fx.tmp.dir, "old_root", io);
    try fx.tmp.dir.createDirPath(io, "root");
    try fx.write("root/new.txt", "new");

    try testing.expect(!driver.watcher.checkRoot());
    try expectRootChanged(&driver);
    try testing.expect(!driver.watcher.checkRoot());
    try expectModelsEqual(&baseline, &driver.model);
}

test "ancestor rename is terminal" {
    const gpa = testing.allocator;
    const io = testing.io;
    var fx: Fixture = try .init(gpa, io, "ancestor/root");
    defer fx.deinit();
    try fx.write("ancestor/root/a.txt", "v1");

    var driver: Driver = try .start(gpa, io, fx.root_abs, fswatch.Options.default);
    defer driver.deinit();
    var baseline = try scanModel(gpa, io, fx.root_abs);
    defer baseline.deinit();

    try fx.tmp.dir.rename("ancestor", fx.tmp.dir, "renamed_ancestor", io);

    try expectRootChanged(&driver);
    try testing.expect(!driver.watcher.checkRoot());
    try expectModelsEqual(&baseline, &driver.model);
}

test "root deletion is terminal and never looks like deletes" {
    const gpa = testing.allocator;
    const io = testing.io;
    var fx: Fixture = try .init(gpa, io, "root");
    defer fx.deinit();
    try fx.write("root/a.txt", "v1");
    try fx.tmp.dir.createDirPath(io, "root/sub");
    try fx.write("root/sub/b.txt", "v1");

    var driver: Driver = try .start(gpa, io, fx.root_abs, fswatch.Options.default);
    defer driver.deinit();
    var baseline = try scanModel(gpa, io, fx.root_abs);
    defer baseline.deinit();

    try fx.tmp.dir.deleteTree(io, "root");

    try expectRootChanged(&driver);
    try testing.expect(!driver.watcher.checkRoot());
    try expectModelsEqual(&baseline, &driver.model);
}

test "alias root symlink resolves to the watched tree" {
    const gpa = testing.allocator;
    const io = testing.io;
    var fx: Fixture = try .init(gpa, io, "real");
    defer fx.deinit();
    try fx.tmp.dir.symLink(io, "real", "link", .{});

    const link_root = try fx.pathAlloc("link");
    defer gpa.free(link_root);

    var driver: Driver = try .start(gpa, io, link_root, fswatch.Options.default);
    defer driver.deinit();
    var plan = ScanPlan.none;

    try fx.write("link/via_alias.txt", "alias");
    try fx.write("real/via_real.txt", "real");

    try testing.expectEqual(Outcome.ok, try driver.pump(&plan, watch_deadline_ms));
    try driver.expectConverged();
    const via_alias = driver.model.entries.get("via_alias.txt") orelse
        return error.TestUnexpectedResult;
    try testing.expectEqualStrings("alias", via_alias.bytes);
    const via_real = driver.model.entries.get("via_real.txt") orelse
        return error.TestUnexpectedResult;
    try testing.expectEqualStrings("real", via_real.bytes);
}

test "alias root with a trailing slash resolves to the watched tree" {
    const gpa = testing.allocator;
    const io = testing.io;
    var fx: Fixture = try .init(gpa, io, "root");
    defer fx.deinit();
    const slash_root = try gpa.printSentinel("{s}/", .{fx.root_abs}, 0);
    defer gpa.free(slash_root);

    var driver: Driver = try .start(gpa, io, slash_root, fswatch.Options.default);
    defer driver.deinit();
    var plan = ScanPlan.none;

    try fx.write("root/slash.txt", "slash");

    try testing.expectEqual(Outcome.ok, try driver.pump(&plan, watch_deadline_ms));
    try driver.expectConverged();
    const slash = driver.model.entries.get("slash.txt") orelse
        return error.TestUnexpectedResult;
    try testing.expectEqualStrings("slash", slash.bytes);
}

test "teardown under active writes completes" {
    const gpa = testing.allocator;
    const io = testing.io;
    var fx: Fixture = try .init(gpa, io, "root");
    defer fx.deinit();

    var iteration: u32 = 0;
    while (iteration < teardown_iterations) : (iteration += 1) {
        var name_buf: [64]u8 = undefined;
        const sub_path = try mem.print(&name_buf, "root/active_{d}.txt", .{iteration});
        try teardownUnderWrites(&fx, sub_path);
    }
}

test "linux max_dirs budget rejects an oversized tree" {
    if (builtin.os.tag != .linux) return;
    const gpa = testing.allocator;
    const io = testing.io;
    var fx: Fixture = try .init(gpa, io, "root");
    defer fx.deinit();
    try fx.tmp.dir.createDirPath(io, "root/sub1");
    try fx.tmp.dir.createDirPath(io, "root/sub2");

    var options = fswatch.Options.default;
    options.max_dirs = 2;
    try testing.expectError(
        error.DirectoryBudgetExceeded,
        fswatch.Watcher.init(gpa, io, fx.root_abs, options),
    );
    options.max_dirs = 3;
    var watcher: fswatch.Watcher = try .init(gpa, io, fx.root_abs, options);
    watcher.deinit();
}

test "linux kernel overflow requires rebuild and keeps hidden directories watched" {
    if (builtin.os.tag != .linux) return;
    const flag = testing.environ.getPosix("FWATCH_OVERFLOW") orelse return;
    if (mem.eql(u8, flag, "0")) return;

    const gpa = testing.allocator;
    const io = testing.io;
    var fx: Fixture = try .init(gpa, io, "root");
    defer fx.deinit();
    try fx.write("root/keep.txt", "keep");

    var driver: Driver = try .start(gpa, io, fx.root_abs, fswatch.Options.default);
    defer driver.deinit();
    var plan = ScanPlan.none;

    const limit = readQueuedEventsLimit(gpa, io);
    const cycles = limit / 2 + 256;
    try churnQueue(&fx, cycles);
    try fx.tmp.dir.createDirPath(io, "root/hidden");
    try fx.write("root/hidden/inside.txt", "v1");

    const first = try awaitRebuild(&driver, overflow_deadline_ms);

    var hook: OverflowHook = .{ .fx = &fx, .cycles = cycles, .calls = 0 };
    var recovery_plan: ScanPlan = .{
        .hook_path = "keep.txt",
        .hook = OverflowHook.fire,
        .hook_ctx = &hook,
        .state = .armed,
    };
    try testing.expectEqual(Outcome.ok, try driver.reconcile(first, &recovery_plan));
    try testing.expectEqual(@as(usize, 1), hook.calls);

    const second = try awaitRebuild(&driver, overflow_deadline_ms);
    try testing.expectEqual(Outcome.ok, try driver.reconcile(second, &plan));
    try fx.write("root/hidden2/inside.txt", "v2");
    try testing.expectEqual(Outcome.ok, try driver.pump(&plan, overflow_deadline_ms));
    try driver.expectConverged();

    const hidden = driver.model.entries.get("hidden/inside.txt") orelse
        return error.TestUnexpectedResult;
    try testing.expectEqualStrings("v1", hidden.bytes);
    const hidden2 = driver.model.entries.get("hidden2/inside.txt") orelse
        return error.TestUnexpectedResult;
    try testing.expectEqualStrings("v2", hidden2.bytes);
}
