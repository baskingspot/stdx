const std = @import("std");
const testing = std.testing;

const prefix_map = @import("stdx").prefix_map;

// The tree is a constant. Shared prefixes are stored once.
const routes: prefix_map.Map(u8) = .initComptime(.{
    .{ "api/", 1 },
    .{ "api/v1/", 2 },
    .{ "static/", 3 },
});

test "exact and longest-prefix lookups" {
    try testing.expectEqual(@as(?u8, 2), routes.get("api/v1/"));
    try testing.expectEqual(@as(?u8, null), routes.get("api/v1/users/42"));
    try testing.expectEqual(@as(?u8, 2), routes.getLongestPrefix("api/v1/users/42"));
    try testing.expectEqual(@as(?u8, 1), routes.getLongestPrefix("api/v2/"));
    try testing.expectEqual(@as(?u8, 3), routes.getLongestPrefix("static/app.js"));
    try testing.expectEqual(@as(usize, 3), routes.count());
}

test "build at runtime" {
    const runtime: prefix_map.Map(u8) = try .init(.{
        .{ "api/", 1 },
        .{ "api/v1/", 2 },
        .{ "static/", 3 },
    }, testing.allocator);
    defer runtime.deinit(testing.allocator);

    try testing.expectEqual(@as(?u8, 2), runtime.getLongestPrefix("api/v1/users/42"));
}
