const std = @import("std");
const Io = std.Io;
const Allocator = std.mem.Allocator;
const testing = std.testing;

const fswatch = @import("stdx").fswatch;

// Start this task with io.concurrent. Cancel its future to stop the watch.
fn watchConfig(
    gpa: Allocator,
    io: Io,
    root: [:0]const u8,
    dirty: *Io.Event,
) !void {
    var watcher: fswatch.Watcher = try .init(gpa, io, root, .default);
    defer watcher.deinit();
    dirty.set(io); // Request the first read after the watch starts.
    while (true) {
        if (try invalidate(try watcher.wait())) dirty.set(io);
    }
}

// Invalidate a cached configuration file, even if its whole directory moved.
fn invalidate(batch: fswatch.Batch) !bool {
    const file = "config/server.toml";
    switch (batch) {
        .changes => |changes| for (changes) |change| {
            switch (change) {
                .path => |path| if (std.mem.eql(u8, path, file)) return true,
                .subtree => |path| if (std.mem.eql(u8, path, "config")) return true,
            }
        },
        .rescan => return true,
        .rebuild => return error.RestartWatcher,
        .root_changed => return error.RootChanged,
    }
    return false;
}

test "cancel the task that owns the watcher" {
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(io, ".", testing.allocator);
    defer testing.allocator.free(root);
    var dirty: Io.Event = .unset;
    var task = try io.concurrent(watchConfig, .{ testing.allocator, io, root, &dirty });
    defer _ = task.cancel(io) catch {};
    try dirty.waitTimeout(io, .{ .duration = .{ .clock = .awake, .raw = .fromSeconds(5) } });
    try testing.expectError(error.Canceled, task.cancel(io));
}

test "a moved directory can replace the configuration" {
    const changes = [_]fswatch.Change{
        .{ .path = "README.md" },
        .{ .subtree = "config" },
    };
    try testing.expect(try invalidate(.{ .changes = &changes }));
    try testing.expect(!try invalidate(.{ .changes = changes[0..1] }));
    try testing.expectError(error.RootChanged, invalidate(.root_changed));
}
