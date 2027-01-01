//! Standalone, opt-in stress and measurement harness for `stdx.fswatch`.
//!
//! Build and run from the repository root:
//!
//!     zig build-exe -O fast --dep fswatch -Mroot=tools/fswatch_stress.zig \
//!       -O fast -Mfswatch=src/fswatch.zig
//!     ./fswatch_stress --help
//!
//! The harness accepts no target path. Each run creates one unique directory
//! under `$TMPDIR` (or `/tmp`), puts every fixture and probe root inside it,
//! and deletes only that directory. Configuration is bounded by `caps`.
//! It exercises the public `Watcher` contract with an independent fixture
//! oracle. Queue overflow saturation is left to the integration suite.

const std = @import("std");
const assert = std.debug.assert;
const print = std.debug.print;
const Io = std.Io;
const mem = std.mem;
const Allocator = mem.Allocator;
const time = std.time;
const builtin = @import("builtin");

const fswatch = @import("fswatch");

const caps = struct {
    const dirs: u32 = 1_048_576;
    const deep_dirs: u32 = 1_024;
    const files_per_dir: u32 = 10_000;
    const files: u64 = 4_000_000;
    const entries: u64 = 5_000_000;
    const burst: u32 = 262_144;
    const rounds: u32 = 10_000;
    const ops: u64 = 4_000_000;
    const quiet_ms: u32 = 5_000;
    const deadline_ms: u32 = 600_000;
    const watch_max_dirs: u32 = 1_048_576;
};

const Shape = enum { wide, deep };

const Config = struct {
    shape: Shape = .wide,
    dirs: u32 = 8,
    files_per_dir: u32 = 2,
    burst: u32 = 16,
    rounds: u32 = 1,
    seed: u64 = 1,
    quiet_ms: u32 = 300,
    deadline_ms: u32 = 30_000,
    watcher_max_dirs: u32 = 0,

    fn totalFiles(self: Config) u64 {
        const dirs_with_files: u64 = if (self.dirs == 1) 1 else @as(u64, self.dirs) - 1;
        return dirs_with_files * @as(u64, self.files_per_dir);
    }

    fn validate(self: Config) error{InvalidConfig}!void {
        if (self.dirs < 1) return error.InvalidConfig;
        if (self.dirs > caps.dirs) return error.InvalidConfig;
        if (self.files_per_dir > caps.files_per_dir) return error.InvalidConfig;
        const total_files = self.totalFiles();
        if (total_files > caps.files) return error.InvalidConfig;
        if (@as(u64, self.dirs) + total_files > caps.entries) return error.InvalidConfig;
        if (self.burst > caps.burst) return error.InvalidConfig;
        if (self.rounds < 1) return error.InvalidConfig;
        if (self.rounds > caps.rounds) return error.InvalidConfig;
        if (@as(u64, self.burst) * @as(u64, self.rounds) > caps.ops) {
            return error.InvalidConfig;
        }
        if (self.quiet_ms < 10) return error.InvalidConfig;
        if (self.quiet_ms > caps.quiet_ms) return error.InvalidConfig;
        if (self.deadline_ms <= self.quiet_ms) return error.InvalidConfig;
        if (self.deadline_ms > caps.deadline_ms) return error.InvalidConfig;
        if (self.watcher_max_dirs > caps.watch_max_dirs) return error.InvalidConfig;
        if (self.watcher_max_dirs != 0 and self.watcher_max_dirs < self.dirs + 16) {
            return error.InvalidConfig;
        }
        if (self.shape == .deep) {
            if (self.dirs > caps.deep_dirs) return error.InvalidConfig;
            const depth: u64 = @as(u64, self.dirs) - 1;
            if (depth * 2 + 8 > 3072) return error.InvalidConfig;
        }
    }

    fn watcherOptions(self: Config) fswatch.Options {
        var options = fswatch.Options.default;
        if (self.watcher_max_dirs != 0) {
            options.max_dirs = self.watcher_max_dirs;
            return options;
        }
        const wanted = @max(@as(u64, options.max_dirs), @as(u64, self.dirs) + 64);
        options.max_dirs = @intCast(@min(wanted, caps.watch_max_dirs));
        return options;
    }
};

const Stats = struct {
    init_ns: u64 = 0,
    reinit_ns: u64 = 0,
    scan_ns: u64 = 0,
    mutation_ns: u64 = 0,
    drain_ns: u64 = 0,
    drain_max_ns: u64 = 0,
    teardown_ns: u64 = 0,
    batches: u64 = 0,
    change_batches: u64 = 0,
    paths: u64 = 0,
    subtrees: u64 = 0,
    rescans: u64 = 0,
    rebuilds: u64 = 0,
    root_changes: u64 = 0,
};

pub fn main(init: std.process.Init) !void {
    const arena = init.arena.allocator();
    const args = try init.minimal.args.toSlice(arena);
    var buffer: [8192]u8 = undefined;
    var stdout: Io.File.Writer = .init(.stdout(), init.io, &buffer);
    const writer = &stdout.interface;
    if (args.len > 1 and isHelp(args[1])) {
        try printUsage(writer);
        try writer.flush();
        return;
    }
    const config = parseArgs(args) catch |err| switch (err) {
        error.InvalidConfig => {
            try printUsage(writer);
            try writer.flush();
            print("fswatch_stress: invalid argument\n", .{});
            std.process.exit(2);
        },
    };
    run(init, config, writer) catch |err| {
        writer.flush() catch |flush_err| {
            print("fswatch_stress: flush failed: {t}\n", .{flush_err});
        };
        print("fswatch_stress: failed: {t}\n", .{err});
        std.process.exit(1);
    };
    try writer.flush();
}

fn isHelp(arg: []const u8) bool {
    return mem.eql(u8, arg, "--help") or mem.eql(u8, arg, "-h");
}

fn printUsage(w: *Io.Writer) !void {
    try w.writeAll(
        \\Usage: fswatch_stress [options]
        \\
        \\Everything runs in one private directory under $TMPDIR (or /tmp).
        \\There is no target path option. Only that directory is removed.
        \\
        \\Options:
        \\  --dirs N               Watched directories including root (default 8)
        \\  --files N              Files in each non-root directory (default 2)
        \\  --shape wide|deep      Sibling leaves or a nested chain (default wide)
        \\  --burst N              Mutations per round (default 16)
        \\  --rounds N             Mutation rounds (default 1)
        \\  --seed N               Deterministic mutation seed (default 1)
        \\  --quiet-ms N           Idle window to end a drain (default 300)
        \\  --deadline-ms N        Hard deadline per drain (default 30000)
        \\  --watcher-max-dirs N   Explicit Linux max_dirs; 0 means auto (default 0)
        \\  -h, --help             Show this help
        \\
        \\Caps:
        \\  dirs<=1048576, deep dirs<=1024, files/dir<=10000, total files<=4000000,
        \\  burst<=262144, rounds<=10000, rounds*burst<=4000000,
        \\  quiet<=5000ms, deadline<=600000ms, watcher-max-dirs<=1048576.
        \\
    );
}

fn parseArgs(args: []const []const u8) error{InvalidConfig}!Config {
    var config: Config = .{};
    var index: usize = 1;
    while (index < args.len) {
        const arg = args[index];
        const value = nextValue(args, &index) catch return error.InvalidConfig;
        if (mem.eql(u8, arg, "--shape")) {
            if (mem.eql(u8, value, "wide")) {
                config.shape = .wide;
            } else if (mem.eql(u8, value, "deep")) {
                config.shape = .deep;
            } else {
                return error.InvalidConfig;
            }
        } else if (mem.eql(u8, arg, "--dirs")) {
            config.dirs = parseUnsigned(u32, value) catch return error.InvalidConfig;
        } else if (mem.eql(u8, arg, "--files")) {
            config.files_per_dir = parseUnsigned(u32, value) catch return error.InvalidConfig;
        } else if (mem.eql(u8, arg, "--burst")) {
            config.burst = parseUnsigned(u32, value) catch return error.InvalidConfig;
        } else if (mem.eql(u8, arg, "--rounds")) {
            config.rounds = parseUnsigned(u32, value) catch return error.InvalidConfig;
        } else if (mem.eql(u8, arg, "--seed")) {
            config.seed = parseUnsigned(u64, value) catch return error.InvalidConfig;
        } else if (mem.eql(u8, arg, "--quiet-ms")) {
            config.quiet_ms = parseUnsigned(u32, value) catch return error.InvalidConfig;
        } else if (mem.eql(u8, arg, "--deadline-ms")) {
            config.deadline_ms = parseUnsigned(u32, value) catch return error.InvalidConfig;
        } else if (mem.eql(u8, arg, "--watcher-max-dirs")) {
            config.watcher_max_dirs = parseUnsigned(u32, value) catch return error.InvalidConfig;
        } else {
            return error.InvalidConfig;
        }
        index += 1;
    }
    try config.validate();
    return config;
}

fn nextValue(args: []const []const u8, index: *usize) ![]const u8 {
    index.* += 1;
    if (index.* >= args.len) return error.InvalidConfig;
    return args[index.*];
}

fn parseUnsigned(comptime T: type, text: []const u8) !T {
    return std.fmt.parseInt(T, text, 10);
}

fn elapsedNs(start: Io.Timestamp, end: Io.Timestamp) u64 {
    const ns = start.durationTo(end).toNanoseconds();
    if (ns <= 0) return 0;
    return @intCast(ns);
}

fn nowNs(io: Io) Io.Timestamp {
    return .now(io, .awake);
}

fn printMs(w: *Io.Writer, name: []const u8, ns: u64) !void {
    const ms = ns / time.ns_per_ms;
    const us = (ns % time.ns_per_ms) / time.ns_per_us;
    try w.print("{s}={d}.{d:0>3}ms\n", .{ name, ms, us });
}

const TrackingAllocator = struct {
    child: Allocator,
    live: std.atomic.Value(usize) = .init(0),
    peak: std.atomic.Value(usize) = .init(0),

    fn init(child: Allocator) TrackingAllocator {
        return .{ .child = child };
    }

    fn allocator(self: *TrackingAllocator) Allocator {
        return .{ .ptr = @ptrCast(self), .vtable = &vtable };
    }

    fn liveBytes(self: *const TrackingAllocator) usize {
        return self.live.load(.monotonic);
    }

    fn peakBytes(self: *const TrackingAllocator) usize {
        return self.peak.load(.monotonic);
    }

    fn onAlloc(self: *TrackingAllocator, len: usize) void {
        const now = self.live.fetchAdd(len, .monotonic) + len;
        _ = self.peak.fetchMax(now, .monotonic);
    }

    fn onFree(self: *TrackingAllocator, len: usize) void {
        _ = self.live.fetchSub(len, .monotonic);
    }

    fn onResize(self: *TrackingAllocator, old_len: usize, new_len: usize) void {
        if (new_len >= old_len) {
            const grew = new_len - old_len;
            const now = self.live.fetchAdd(grew, .monotonic) + grew;
            _ = self.peak.fetchMax(now, .monotonic);
        } else {
            _ = self.live.fetchSub(old_len - new_len, .monotonic);
        }
    }

    fn cast(ctx: *anyopaque) *TrackingAllocator {
        return @ptrCast(@alignCast(ctx));
    }

    const vtable: Allocator.VTable = .{
        .alloc = allocFn,
        .resize = resizeFn,
        .remap = remapFn,
        .free = freeFn,
    };

    fn allocFn(ctx: *anyopaque, len: usize, alignment: mem.Alignment, ret_addr: usize) ?[*]u8 {
        const self = cast(ctx);
        const ptr = self.child.vtable.alloc(self.child.ptr, len, alignment, ret_addr) orelse
            return null;
        self.onAlloc(len);
        return ptr;
    }

    fn resizeFn(
        ctx: *anyopaque,
        memory: []u8,
        alignment: mem.Alignment,
        new_len: usize,
        ret_addr: usize,
    ) bool {
        const self = cast(ctx);
        if (!self.child.vtable.resize(self.child.ptr, memory, alignment, new_len, ret_addr)) {
            return false;
        }
        self.onResize(memory.len, new_len);
        return true;
    }

    fn remapFn(
        ctx: *anyopaque,
        memory: []u8,
        alignment: mem.Alignment,
        new_len: usize,
        ret_addr: usize,
    ) ?[*]u8 {
        const self = cast(ctx);
        const ptr = self.child.vtable.remap(
            self.child.ptr,
            memory,
            alignment,
            new_len,
            ret_addr,
        ) orelse return null;
        self.onResize(memory.len, new_len);
        return ptr;
    }

    fn freeFn(
        ctx: *anyopaque,
        memory: []u8,
        alignment: mem.Alignment,
        ret_addr: usize,
    ) void {
        const self = cast(ctx);
        self.child.vtable.free(self.child.ptr, memory, alignment, ret_addr);
        self.onFree(memory.len);
    }
};

const EntryKind = enum { directory, file };

const TreeEntry = struct {
    kind: EntryKind,
    size: u64,
    hash: u64,
};

fn hashBytes(bytes: []const u8) u64 {
    var hash: u64 = 0xcbf29ce484222325;
    for (bytes) |byte| {
        hash ^= byte;
        hash *%= 0x100000001b3;
    }
    return hash;
}

fn isWithin(path: []const u8, parent: []const u8) bool {
    if (path.len == parent.len) return mem.eql(u8, path, parent);
    if (path.len < parent.len + 1) return false;
    if (!mem.startsWith(u8, path, parent)) return false;
    return path[parent.len] == '/';
}

const TreeMap = struct {
    gpa: Allocator,
    arena: std.heap.ArenaAllocator,
    entries: std.StringHashMapUnmanaged(TreeEntry) = .empty,

    fn init(gpa: Allocator) TreeMap {
        return .{ .gpa = gpa, .arena = .init(gpa) };
    }

    fn deinit(self: *TreeMap) void {
        self.entries.deinit(self.gpa);
        self.arena.deinit();
        self.* = undefined;
    }

    fn clearAll(self: *TreeMap) void {
        self.entries.clearRetainingCapacity();
        _ = self.arena.reset(.retain_capacity);
    }

    fn putDir(self: *TreeMap, rel: []const u8) !void {
        try self.put(rel, .{ .kind = .directory, .size = 0, .hash = 0 });
    }

    fn putFile(self: *TreeMap, rel: []const u8, data: []const u8) !void {
        try self.put(rel, .{
            .kind = .file,
            .size = data.len,
            .hash = hashBytes(data),
        });
    }

    fn put(self: *TreeMap, rel: []const u8, entry: TreeEntry) !void {
        if (self.entries.getPtr(rel)) |existing| {
            existing.* = entry;
            return;
        }
        const key = try self.arena.allocator().dupe(u8, rel);
        try self.entries.put(self.gpa, key, entry);
    }

    fn remove(self: *TreeMap, rel: []const u8) void {
        _ = self.entries.remove(rel);
    }

    fn removeSubtree(self: *TreeMap, rel: []const u8) !void {
        // The model always stores a directory before its children. A deleted
        // file cannot own any descendants, so avoid a table walk per unlink.
        const entry = self.entries.get(rel) orelse return;
        if (entry.kind == .file) return self.remove(rel);
        var doomed: std.ArrayList([]const u8) = .empty;
        defer doomed.deinit(self.gpa);
        var it = self.entries.iterator();
        while (it.next()) |item| {
            if (isWithin(item.key_ptr.*, rel)) {
                try doomed.append(self.gpa, item.key_ptr.*);
            }
        }
        for (doomed.items) |key| _ = self.entries.remove(key);
    }
};

fn entryEql(a: TreeEntry, b: TreeEntry) bool {
    return a.kind == b.kind and a.size == b.size and a.hash == b.hash;
}

fn kindName(kind: EntryKind) []const u8 {
    return switch (kind) {
        .directory => "dir",
        .file => "file",
    };
}

fn compareTrees(expected: *const TreeMap, actual: *const TreeMap, out: *Io.Writer) !void {
    var mismatches: u32 = 0;
    var expected_it = expected.entries.iterator();
    while (expected_it.next()) |item| {
        const rel = item.key_ptr.*;
        const wanted = item.value_ptr.*;
        if (actual.entries.get(rel)) |found| {
            if (!entryEql(wanted, found)) {
                mismatches += 1;
                if (mismatches <= 5) {
                    try out.print(
                        "oracle mismatch: {s}: expected {s} size={d}, model {s} size={d}\n",
                        .{
                            rel,
                            kindName(wanted.kind),
                            wanted.size,
                            kindName(found.kind),
                            found.size,
                        },
                    );
                }
            }
        } else {
            mismatches += 1;
            if (mismatches <= 5) {
                try out.print("oracle mismatch: missing from model: {s}\n", .{rel});
            }
        }
    }
    var actual_it = actual.entries.iterator();
    while (actual_it.next()) |item| {
        const rel = item.key_ptr.*;
        if (expected.entries.get(rel) == null) {
            mismatches += 1;
            if (mismatches <= 5) {
                try out.print("oracle mismatch: unexpected in model: {s}\n", .{rel});
            }
        }
    }
    if (mismatches != 0) return error.OracleMismatch;
}

fn verifyOracle(expected: *const TreeMap, model: *const TreeMap, out: *Io.Writer) !void {
    compareTrees(expected, model, out) catch |err| switch (err) {
        error.OracleMismatch => {
            try out.print(
                "oracle summary: expected_entries={d} model_entries={d}\n",
                .{ expected.entries.count(), model.entries.count() },
            );
            return err;
        },
        else => return err,
    };
}

const read_limit = 4096;

fn scanOpenTree(io: Io, dir: Io.Dir, prefix: []const u8, map: *TreeMap) !void {
    var walker = try dir.walk(map.gpa);
    defer walker.deinit();
    var data_buf: [read_limit]u8 = undefined;
    var path_buf: [Io.Dir.max_path_bytes]u8 = undefined;
    while (try walker.next(io)) |item| {
        const rel = if (prefix.len == 0)
            item.path
        else
            try mem.print(&path_buf, "{s}/{s}", .{ prefix, item.path });
        switch (item.kind) {
            .directory => try map.putDir(rel),
            .file => {
                const bytes = try item.dir.readFile(io, item.basename, &data_buf);
                if (bytes.len == data_buf.len) return error.FileTooLarge;
                try map.putFile(rel, bytes);
            },
            else => return error.UnsupportedEntryKind,
        }
    }
}

fn fullScan(io: Io, root_z: [:0]const u8, map: *TreeMap) !void {
    var root: Io.Dir = try .openDirAbsolute(io, root_z, .{ .iterate = true });
    defer root.close(io);
    map.clearAll();
    try scanOpenTree(io, root, "", map);
}

fn refreshFile(io: Io, root: Io.Dir, map: *TreeMap, rel: []const u8) !void {
    var data_buf: [read_limit]u8 = undefined;
    const bytes = try root.readFile(io, rel, &data_buf);
    if (bytes.len == data_buf.len) return error.FileTooLarge;
    try map.putFile(rel, bytes);
}

fn refreshSubtree(io: Io, root: Io.Dir, map: *TreeMap, rel: []const u8) !void {
    const stat = root.statFile(io, rel, .{ .follow_symlinks = false }) catch |err| switch (err) {
        error.FileNotFound, error.NotDir => {
            try map.removeSubtree(rel);
            return;
        },
        else => return err,
    };
    switch (stat.kind) {
        .directory => {
            var sub = try root.openDir(io, rel, .{ .iterate = true });
            defer sub.close(io);
            try map.removeSubtree(rel);
            try map.putDir(rel);
            try scanOpenTree(io, sub, rel, map);
        },
        .file => try refreshFile(io, root, map, rel),
        else => return error.UnsupportedEntryKind,
    }
}

fn refreshPath(io: Io, root: Io.Dir, map: *TreeMap, rel: []const u8) !void {
    const stat = root.statFile(io, rel, .{ .follow_symlinks = false }) catch |err| switch (err) {
        error.FileNotFound, error.NotDir => {
            try map.removeSubtree(rel);
            return;
        },
        else => return err,
    };
    switch (stat.kind) {
        .directory => try refreshSubtree(io, root, map, rel),
        .file => try refreshFile(io, root, map, rel),
        else => return error.UnsupportedEntryKind,
    }
}

const OwnedTemp = struct {
    io: Io,
    base: Io.Dir,
    owned: Io.Dir,
    name: []const u8,
    owned_abs: []const u8,

    fn create(arena: Allocator, io: Io, tmp_path: []const u8) !OwnedTemp {
        var base: Io.Dir = try .openDirAbsolute(io, tmp_path, .{});
        errdefer base.close(io);
        var canon_buf: [Io.Dir.max_path_bytes]u8 = undefined;
        const n = try base.realPath(io, &canon_buf);
        const base_abs = try arena.dupe(u8, canon_buf[0..n]);
        var nonce: [8]u8 = undefined;
        var attempt: u8 = 0;
        while (attempt < 8) : (attempt += 1) {
            io.random(&nonce);
            var name_buf: [64]u8 = undefined;
            const value = mem.readInt(u64, &nonce, .little);
            const name = try mem.print(
                &name_buf,
                "stdx-fswatch-stress-{x:0>16}",
                .{value},
            );
            base.createDir(io, name, .default_dir) catch |err| switch (err) {
                error.PathAlreadyExists => continue,
                else => return err,
            };
            errdefer base.deleteDir(io, name) catch |err| {
                print("fswatch_stress: cleanup failed: {t}\n", .{err});
            };
            const owned = try base.openDir(io, name, .{ .iterate = true, .follow_symlinks = false });
            errdefer owned.close(io);
            const name_copy = try arena.dupe(u8, name);
            const owned_abs = try Io.Dir.path.join(arena, &.{ base_abs, name_copy });
            return .{
                .io = io,
                .base = base,
                .owned = owned,
                .name = name_copy,
                .owned_abs = owned_abs,
            };
        }
        return error.TempDirNameExhausted;
    }

    fn join(self: *const OwnedTemp, arena: Allocator, rel: []const u8) ![]const u8 {
        return Io.Dir.path.join(arena, &.{ self.owned_abs, rel });
    }

    fn cleanup(self: *OwnedTemp) void {
        self.owned.close(self.io);
        self.base.deleteTree(self.io, self.name) catch |err| {
            print(
                "fswatch_stress: cleanup of {s} failed: {t}\n",
                .{ self.owned_abs, err },
            );
        };
        self.base.close(self.io);
        self.* = undefined;
    }
};

fn fillFiles(
    io: Io,
    dir: Io.Dir,
    dir_rel: []const u8,
    count: u32,
    dir_index: u32,
    expected: *TreeMap,
) !void {
    var name_buf: [32]u8 = undefined;
    var payload_buf: [128]u8 = undefined;
    var path_buf: [Io.Dir.max_path_bytes]u8 = undefined;
    var f: u32 = 0;
    while (f < count) : (f += 1) {
        const file_name = try mem.print(&name_buf, "f{d:0>4}", .{f});
        const payload = try mem.print(&payload_buf, "v0:{d}:{d}", .{ dir_index, f });
        try dir.writeFile(io, .{ .sub_path = file_name, .data = payload });
        const rel = if (dir_rel.len == 0)
            file_name
        else
            try mem.print(&path_buf, "{s}/{s}", .{ dir_rel, file_name });
        try expected.putFile(rel, payload);
    }
}

fn buildWide(io: Io, root: Io.Dir, config: Config, expected: *TreeMap) !void {
    if (config.dirs == 1) {
        try fillFiles(io, root, "", config.files_per_dir, 0, expected);
        return;
    }
    var name_buf: [32]u8 = undefined;
    var i: u32 = 0;
    while (i + 1 < config.dirs) : (i += 1) {
        const name = try mem.print(&name_buf, "d{d:0>5}", .{i});
        try root.createDir(io, name, .default_dir);
        var leaf = try root.openDir(io, name, .{ .iterate = true });
        defer leaf.close(io);
        try expected.putDir(name);
        try fillFiles(io, leaf, name, config.files_per_dir, i, expected);
    }
}

fn buildDeep(io: Io, root: Io.Dir, config: Config, expected: *TreeMap) !void {
    if (config.dirs == 1) {
        try fillFiles(io, root, "", config.files_per_dir, 0, expected);
        return;
    }
    var prefix_buf: [Io.Dir.max_path_bytes]u8 = undefined;
    var prefix_len: usize = 0;
    var current: ?Io.Dir = null;
    defer if (current) |*dir| dir.close(io);
    var level: u32 = 1;
    while (level < config.dirs) : (level += 1) {
        const parent = if (current) |dir| dir else root;
        try parent.createDir(io, "n", .default_dir);
        const child = try parent.openDir(io, "n", .{ .iterate = true });
        if (current) |*old| old.close(io);
        current = child;
        if (prefix_len == 0) {
            prefix_buf[0] = 'n';
            prefix_len = 1;
        } else {
            prefix_buf[prefix_len] = '/';
            prefix_buf[prefix_len + 1] = 'n';
            prefix_len += 2;
        }
        const prefix = prefix_buf[0..prefix_len];
        try expected.putDir(prefix);
        try fillFiles(io, child, prefix, config.files_per_dir, level, expected);
    }
}

fn buildFixture(io: Io, root_z: [:0]const u8, config: Config, expected: *TreeMap) !void {
    var root: Io.Dir = try .openDirAbsolute(io, root_z, .{ .iterate = true });
    defer root.close(io);
    switch (config.shape) {
        .wide => try buildWide(io, root, config, expected),
        .deep => try buildDeep(io, root, config, expected),
    }
}

const Rng = struct {
    state: u64,

    fn init(seed: u64) Rng {
        return .{ .state = if (seed == 0) 0x9e3779b97f4a7c15 else seed };
    }

    fn next(self: *Rng) u64 {
        self.state +%= 0x9e3779b97f4a7c15;
        var z = self.state;
        z = (z ^ (z >> 30)) *% 0xbf58476d1ce4e5b9;
        z = (z ^ (z >> 27)) *% 0x94d049bb133111eb;
        return z ^ (z >> 31);
    }

    fn below(self: *Rng, bound: u32) u32 {
        assert(bound != 0);
        return @intCast(self.next() % bound);
    }
};

const Mutator = struct {
    rng: Rng,
    gpa: Allocator,
    arena: Allocator,
    files: std.ArrayList([]const u8) = .empty,
    dirs: std.ArrayList([]const u8) = .empty,
    seq: u64 = 0,

    fn init(seed: u64, gpa: Allocator, arena: Allocator) Mutator {
        return .{ .rng = .init(seed), .gpa = gpa, .arena = arena };
    }

    fn deinit(self: *Mutator) void {
        self.files.deinit(self.gpa);
        self.dirs.deinit(self.gpa);
        self.* = undefined;
    }

    fn populate(self: *Mutator, expected: *const TreeMap) !void {
        try self.dirs.append(self.gpa, "");
        var it = expected.entries.iterator();
        while (it.next()) |item| {
            if (item.value_ptr.kind == .directory) {
                try self.dirs.append(self.gpa, item.key_ptr.*);
            } else {
                try self.files.append(self.gpa, item.key_ptr.*);
            }
        }
    }

    fn runBurst(self: *Mutator, io: Io, root: Io.Dir, burst: u32, expected: *TreeMap) !void {
        var payload_buf: [128]u8 = undefined;
        var name_buf: [64]u8 = undefined;
        var path_buf: [Io.Dir.max_path_bytes]u8 = undefined;
        var op: u32 = 0;
        while (op < burst) : (op += 1) {
            self.seq += 1;
            const choice = self.rng.below(100);
            if (self.files.items.len == 0 or choice < 20) {
                const dir = self.dirs.items[self.rng.below(@intCast(self.dirs.items.len))];
                const name = try mem.print(&name_buf, "b{d:0>6}", .{self.seq});
                const rel = if (dir.len == 0)
                    name
                else
                    try mem.print(&path_buf, "{s}/{s}", .{ dir, name });
                const payload = try mem.print(&payload_buf, "new:{d}", .{self.seq});
                try root.writeFile(io, .{ .sub_path = rel, .data = payload });
                try self.files.append(self.gpa, try self.arena.dupe(u8, rel));
                try expected.putFile(rel, payload);
            } else if (choice < 35) {
                const idx = self.rng.below(@intCast(self.files.items.len));
                const rel = self.files.items[idx];
                root.deleteFile(io, rel) catch |err| switch (err) {
                    error.FileNotFound => {},
                    else => return err,
                };
                expected.remove(rel);
            } else {
                const idx = self.rng.below(@intCast(self.files.items.len));
                const rel = self.files.items[idx];
                const payload = try mem.print(&payload_buf, "put:{d}", .{self.seq});
                try root.writeFile(io, .{ .sub_path = rel, .data = payload });
                try expected.putFile(rel, payload);
            }
        }
    }
};

const Session = struct {
    gpa: Allocator,
    io: Io,
    root_z: [:0]const u8,
    options: fswatch.Options,
    watcher: ?fswatch.Watcher = null,
    stats: Stats = .{},

    fn watcherPtr(self: *Session) !*fswatch.Watcher {
        if (self.watcher) |*watcher| return watcher;
        return error.NotArmed;
    }

    fn disarm(self: *Session) void {
        if (self.watcher) |*watcher| {
            const start = nowNs(self.io);
            watcher.deinit();
            self.stats.teardown_ns += elapsedNs(start, nowNs(self.io));
            self.watcher = null;
        }
    }

    fn rearm(self: *Session) !void {
        self.disarm();
        const start = nowNs(self.io);
        const watcher = try fswatch.Watcher.init(self.gpa, self.io, self.root_z, self.options);
        self.watcher = watcher;
        self.stats.reinit_ns += elapsedNs(start, nowNs(self.io));
    }
};

fn scanModel(session: *Session, model: *TreeMap) !void {
    const watcher = try session.watcherPtr();
    if (!watcher.checkRoot()) return error.RootChangedUnexpected;
    const start = nowNs(session.io);
    try fullScan(session.io, session.root_z, model);
    session.stats.scan_ns += elapsedNs(start, nowNs(session.io));
    if (!watcher.checkRoot()) return error.RootChangedUnexpected;
}

fn applyBatch(session: *Session, model: *TreeMap, batch: fswatch.Batch) !void {
    const io = session.io;
    switch (batch) {
        .changes => |changes| {
            session.stats.change_batches += 1;
            var root: Io.Dir = try .openDirAbsolute(io, session.root_z, .{ .iterate = true });
            defer root.close(io);
            for (changes) |change| {
                switch (change) {
                    .path => |rel| {
                        session.stats.paths += 1;
                        if (rel.len == 0) {
                            try scanModel(session, model);
                        } else {
                            try refreshPath(io, root, model, rel);
                        }
                    },
                    .subtree => |rel| {
                        session.stats.subtrees += 1;
                        if (rel.len == 0) {
                            try scanModel(session, model);
                        } else {
                            try refreshSubtree(io, root, model, rel);
                        }
                    },
                }
            }
        },
        .rescan => {
            session.stats.rescans += 1;
            try scanModel(session, model);
        },
        .rebuild => {
            session.stats.rebuilds += 1;
            try session.rearm();
            try scanModel(session, model);
        },
        .root_changed => {
            session.stats.root_changes += 1;
            return error.RootChangedUnexpected;
        },
    }
}

fn pollReadiness(io: Io, watcher: *fswatch.Watcher, timeout_ms: i32) !void {
    const fd = watcher.readinessFd();
    if (fd < 0) {
        const delay: Io.Duration = .fromMilliseconds(@max(1, timeout_ms));
        try io.sleep(delay, .awake);
        return;
    }
    var fds = [_]std.posix.pollfd{.{
        .fd = fd,
        .events = std.posix.POLL.IN,
        .revents = 0,
    }};
    _ = try std.posix.poll(&fds, timeout_ms);
}

fn drain(session: *Session, model: *TreeMap, quiet_ms: u32, deadline_ms: u32) !void {
    const io = session.io;
    const quiet_ns = @as(u64, quiet_ms) * time.ns_per_ms;
    const deadline_ns = @as(u64, deadline_ms) * time.ns_per_ms;
    const start = nowNs(io);
    var last_activity = start;
    while (true) {
        var progressed = false;
        while (true) {
            const watcher = try session.watcherPtr();
            if (!watcher.checkRoot()) return error.RootChangedUnexpected;
            const maybe_batch = try watcher.next();
            const batch = maybe_batch orelse break;
            progressed = true;
            session.stats.batches += 1;
            try applyBatch(session, model, batch);
        }
        const now = nowNs(io);
        if (progressed) last_activity = now;
        const total = elapsedNs(start, now);
        const idle = elapsedNs(last_activity, now);
        if (idle >= quiet_ns) return;
        if (total >= deadline_ns) return error.DrainTimeout;
        const remaining_quiet = quiet_ns - idle;
        const remaining_total = deadline_ns - total;
        var wait_ns = @min(remaining_quiet, remaining_total);
        wait_ns = @min(wait_ns, 25 * time.ns_per_ms);
        const timeout_ms: i32 = @intCast(@max(1, wait_ns / time.ns_per_ms));
        const watcher = try session.watcherPtr();
        try pollReadiness(io, watcher, timeout_ms);
    }
}

fn runMkdirProbe(
    io: Io,
    session: *Session,
    root_z: [:0]const u8,
    model: *TreeMap,
    expected: *TreeMap,
    config: Config,
    out: *Io.Writer,
) !void {
    var root: Io.Dir = try .openDirAbsolute(io, root_z, .{ .iterate = true });
    defer root.close(io);
    try root.createDir(io, "newdir", .default_dir);
    try expected.putDir("newdir");
    try root.writeFile(io, .{ .sub_path = "newdir/probe.txt", .data = "mkdir-v1" });
    try expected.putFile("newdir/probe.txt", "mkdir-v1");
    try drain(session, model, config.quiet_ms, config.deadline_ms);
    try verifyOracle(expected, model, out);
    try root.writeFile(io, .{ .sub_path = "newdir/probe.txt", .data = "mkdir-v2" });
    try expected.putFile("newdir/probe.txt", "mkdir-v2");
    try drain(session, model, config.quiet_ms, config.deadline_ms);
    try verifyOracle(expected, model, out);
    try root.createDir(io, "newdir2", .default_dir);
    try expected.putDir("newdir2");
    try root.writeFile(io, .{ .sub_path = "newdir2/instant.txt", .data = "instant-v1" });
    try root.writeFile(io, .{ .sub_path = "newdir2/instant.txt", .data = "instant-v2" });
    try expected.putFile("newdir2/instant.txt", "instant-v2");
    try drain(session, model, config.quiet_ms, config.deadline_ms);
    try verifyOracle(expected, model, out);
}

fn runMoveProbe(
    io: Io,
    temp: *OwnedTemp,
    root_z: [:0]const u8,
    session: *Session,
    model: *TreeMap,
    expected: *TreeMap,
    config: Config,
    out: *Io.Writer,
) !void {
    var stage = try temp.owned.openDir(io, "stage", .{ .iterate = true });
    defer stage.close(io);
    try stage.createDirPath(io, "moved/sub");
    var sub = try stage.openDir(io, "moved/sub", .{});
    defer sub.close(io);
    try sub.writeFile(io, .{ .sub_path = "in.txt", .data = "move-v1" });
    try temp.owned.rename("stage/moved", temp.owned, "root/moved", io);
    try expected.putDir("moved");
    try expected.putDir("moved/sub");
    try expected.putFile("moved/sub/in.txt", "move-v1");
    try drain(session, model, config.quiet_ms, config.deadline_ms);
    try verifyOracle(expected, model, out);
    var root: Io.Dir = try .openDirAbsolute(io, root_z, .{ .iterate = true });
    defer root.close(io);
    try root.writeFile(io, .{ .sub_path = "moved/sub/in.txt", .data = "move-v2" });
    try expected.putFile("moved/sub/in.txt", "move-v2");
    try drain(session, model, config.quiet_ms, config.deadline_ms);
    try verifyOracle(expected, model, out);
}

fn runRootProbe(gpa: Allocator, arena: Allocator, io: Io, temp: *OwnedTemp) !void {
    try temp.owned.createDir(io, "root-probe", .default_dir);
    var probe_dir = try temp.owned.openDir(io, "root-probe", .{});
    try probe_dir.writeFile(io, .{ .sub_path = "a.txt", .data = "root" });
    probe_dir.close(io);
    const probe_abs = try temp.join(arena, "root-probe");
    const probe_z = try arena.dupeSentinel(u8, probe_abs, 0);
    const options = fswatch.Options.default;
    var watcher = try fswatch.Watcher.init(gpa, io, probe_z, options);
    defer watcher.deinit();
    if (!watcher.checkRoot()) return error.RootProbeInvalidStart;
    try temp.owned.rename("root-probe", temp.owned, "root-probe-moved", io);
    const start = nowNs(io);
    var detected = false;
    while (elapsedNs(start, nowNs(io)) < 2 * time.ns_per_s) {
        if (!watcher.checkRoot()) {
            detected = true;
            break;
        }
        const maybe_batch = try watcher.next();
        if (maybe_batch) |batch| {
            if (std.meta.activeTag(batch) == .root_changed) {
                detected = true;
                break;
            }
        }
        try pollReadiness(io, &watcher, 20);
    }
    if (!detected) return error.RootChangeNotDetected;
}

fn waitForRebuild(
    io: Io,
    watcher: *fswatch.Watcher,
    quiet_ms: u32,
    deadline_ms: u32,
) !bool {
    const quiet_ns = @as(u64, quiet_ms) * time.ns_per_ms;
    const deadline_ns = @as(u64, deadline_ms) * time.ns_per_ms;
    const start = nowNs(io);
    var last_activity = start;
    while (true) {
        var progressed = false;
        while (true) {
            if (!watcher.checkRoot()) return error.RootChangedUnexpected;
            const maybe_batch = try watcher.next();
            const batch = maybe_batch orelse break;
            progressed = true;
            switch (std.meta.activeTag(batch)) {
                .rebuild => return true,
                .root_changed => return error.RootChangedUnexpected,
                else => {},
            }
        }
        const now = nowNs(io);
        if (progressed) last_activity = now;
        const total = elapsedNs(start, now);
        const idle = elapsedNs(last_activity, now);
        if (idle >= quiet_ns) return false;
        if (total >= deadline_ns) return false;
        const wait_ns = @min(@min(quiet_ns - idle, deadline_ns - total), 25 * time.ns_per_ms);
        const timeout_ms: i32 = @intCast(@max(1, wait_ns / time.ns_per_ms));
        try pollReadiness(io, watcher, timeout_ms);
    }
}

fn runCoverageProbe(
    gpa: Allocator,
    arena: Allocator,
    io: Io,
    temp: *OwnedTemp,
    quiet_ms: u32,
) !void {
    try temp.owned.createDir(io, "cov-root", .default_dir);
    const cov_abs = try temp.join(arena, "cov-root");
    const cov_z = try arena.dupeSentinel(u8, cov_abs, 0);
    var options = fswatch.Options.default;
    options.max_dirs = 4;
    var watcher = try fswatch.Watcher.init(gpa, io, cov_z, options);
    defer watcher.deinit();
    var root: Io.Dir = try .openDirAbsolute(io, cov_z, .{ .iterate = true });
    defer root.close(io);
    var name_buf: [32]u8 = undefined;
    var i: u32 = 0;
    while (i < 16) : (i += 1) {
        const name = try mem.print(&name_buf, "c{d}", .{i});
        try root.createDir(io, name, .default_dir);
        if (try waitForRebuild(io, &watcher, quiet_ms, 2_000)) return;
    }
    return error.CoverageLossNotDetected;
}

fn run(init: std.process.Init, config: Config, out: *Io.Writer) !void {
    const io = init.io;
    const gpa = init.gpa;
    const arena = init.arena.allocator();
    const tmp_env = init.environ_map.get("TMPDIR") orelse "/tmp";
    const tmp_base = if (tmp_env.len != 0 and Io.Dir.path.isAbsolute(tmp_env))
        tmp_env
    else
        "/tmp";
    var temp: OwnedTemp = try .create(arena, io, tmp_base);
    defer temp.cleanup();
    try out.print(
        "config shape={t} dirs={d} files_per_dir={d} total_files={d} " ++
            "burst={d} rounds={d} seed={d} quiet_ms={d} deadline_ms={d}\n",
        .{
            config.shape,
            config.dirs,
            config.files_per_dir,
            config.totalFiles(),
            config.burst,
            config.rounds,
            config.seed,
            config.quiet_ms,
            config.deadline_ms,
        },
    );
    try out.flush();
    const fixture_start = nowNs(io);
    try temp.owned.createDir(io, "root", .default_dir);
    try temp.owned.createDir(io, "stage", .default_dir);
    const root_abs = try temp.join(arena, "root");
    const root_z = try arena.dupeSentinel(u8, root_abs, 0);
    var expected: TreeMap = .init(gpa);
    defer expected.deinit();
    try buildFixture(io, root_z, config, &expected);
    const fixture_ns = elapsedNs(fixture_start, nowNs(io));
    var model: TreeMap = .init(gpa);
    defer model.deinit();
    const options = config.watcherOptions();
    var tracking: TrackingAllocator = .init(gpa);
    const init_start = nowNs(io);
    const first = try fswatch.Watcher.init(tracking.allocator(), io, root_z, options);
    var session: Session = .{
        .gpa = tracking.allocator(),
        .io = io,
        .root_z = root_z,
        .options = options,
        .watcher = first,
    };
    defer session.disarm();
    session.stats.init_ns = elapsedNs(init_start, nowNs(io));
    const live_after_init = tracking.liveBytes();
    try scanModel(&session, &model);
    try verifyOracle(&expected, &model, out);
    try drain(&session, &model, config.quiet_ms, config.deadline_ms);
    try verifyOracle(&expected, &model, out);
    var mutator: Mutator = .init(config.seed, gpa, arena);
    defer mutator.deinit();
    try mutator.populate(&expected);
    var round: u32 = 0;
    while (round < config.rounds) : (round += 1) {
        var root: Io.Dir = try .openDirAbsolute(io, root_z, .{ .iterate = true });
        defer root.close(io);
        const mutation_start = nowNs(io);
        try mutator.runBurst(io, root, config.burst, &expected);
        session.stats.mutation_ns += elapsedNs(mutation_start, nowNs(io));
        const drain_start = nowNs(io);
        try drain(&session, &model, config.quiet_ms, config.deadline_ms);
        const drain_ns = elapsedNs(drain_start, nowNs(io));
        session.stats.drain_ns += drain_ns;
        session.stats.drain_max_ns = @max(session.stats.drain_max_ns, drain_ns);
        try verifyOracle(&expected, &model, out);
    }
    const mkdir_start = nowNs(io);
    try runMkdirProbe(io, &session, root_z, &model, &expected, config, out);
    const mkdir_ns = elapsedNs(mkdir_start, nowNs(io));
    const move_start = nowNs(io);
    try runMoveProbe(io, &temp, root_z, &session, &model, &expected, config, out);
    const move_ns = elapsedNs(move_start, nowNs(io));
    try verifyOracle(&expected, &model, out);
    session.disarm();
    const live_after_teardown = tracking.liveBytes();
    const peak = tracking.peakBytes();
    try runRootProbe(gpa, arena, io, &temp);
    var coverage_state: enum { ok, skipped } = .skipped;
    if (builtin.os.tag == .linux) {
        try runCoverageProbe(gpa, arena, io, &temp, config.quiet_ms);
        coverage_state = .ok;
    }
    try printMs(out, "fixture_ms", fixture_ns);
    try printMs(out, "startup_ms", session.stats.init_ns);
    try printMs(out, "scan_ms", session.stats.scan_ns);
    try printMs(out, "mutation_ms", session.stats.mutation_ns);
    try printMs(out, "drain_ms", session.stats.drain_ns);
    try printMs(out, "drain_max_ms", session.stats.drain_max_ns);
    try printMs(out, "teardown_ms", session.stats.teardown_ns);
    try printMs(out, "probe_mkdir_ms", mkdir_ns);
    try printMs(out, "probe_move_ms", move_ns);
    try out.print("alloc_peak_bytes={d}\n", .{peak});
    try out.print("alloc_after_init_bytes={d}\n", .{live_after_init});
    try out.print("alloc_after_teardown_bytes={d}\n", .{live_after_teardown});
    try out.print(
        "batches={d} change_batches={d} paths={d} subtrees={d} " ++
            "rescans={d} rebuilds={d} root_changes={d}\n",
        .{
            session.stats.batches,
            session.stats.change_batches,
            session.stats.paths,
            session.stats.subtrees,
            session.stats.rescans,
            session.stats.rebuilds,
            session.stats.root_changes,
        },
    );
    try printMs(out, "reinit_ms", session.stats.reinit_ns);
    try out.print("oracle_entries={d}\n", .{expected.entries.count()});
    try out.writeAll("root_detection=ok\n");
    try out.print("coverage_detection={t}\n", .{coverage_state});
    if (live_after_teardown != 0) return error.WatcherLeakedAllocations;
    try out.writeAll("stress: ok\n");
}
