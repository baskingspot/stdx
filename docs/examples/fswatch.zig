const std = @import("std");
const testing = std.testing;

const fswatch = @import("stdx").fswatch;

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

test "a moved directory can replace the configuration" {
    const changes = [_]fswatch.Change{
        .{ .path = "README.md" },
        .{ .subtree = "config" },
    };
    try testing.expect(try invalidate(.{ .changes = &changes }));
    try testing.expect(!try invalidate(.{ .changes = changes[0..1] }));
    try testing.expectError(error.RootChanged, invalidate(.root_changed));
}
