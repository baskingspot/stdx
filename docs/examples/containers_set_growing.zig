const std = @import("std");
const testing = std.testing;

const set = @import("stdx").set;
// The key count is known only at runtime, so the set grows instead of
// declaring a capacity. Every call that can allocate takes the allocator.
const Names = set.Growing.String;

test "a growing set takes an unknown number of keys" {
    var names: Names = .empty;
    defer names.deinit(testing.allocator);

    for ([_][]const u8{ "source_env", "realpath.dirname", "use", "use" }) |name| {
        // A duplicate reports false, the same as the bounded form.
        _ = try names.add(testing.allocator, name);
    }
    try testing.expectEqual(3, names.count());
    try testing.expect(names.contains("realpath.dirname"));
    try testing.expect(!names.contains("source"));

    // The algebra takes the allocator only where it inserts: `intersect`
    // removes, and the set keeps the storage it already has.
    var other: Names = .empty;
    defer other.deinit(testing.allocator);
    _ = try other.add(testing.allocator, "use");

    names.intersect(&other);
    try testing.expectEqual(1, names.count());
    try testing.expect(names.contains("use"));
}

test "iteration yields the keys, order aside" {
    var names: Names = .empty;
    defer names.deinit(testing.allocator);
    for ([_][]const u8{ "alpha", "beta" }) |name| _ = try names.add(testing.allocator, name);

    var seen: usize = 0;
    var keys = names.keys();
    while (keys.next()) |name| {
        try testing.expect(names.contains(name));
        seen += 1;
    }
    try testing.expectEqual(2, seen);
}
