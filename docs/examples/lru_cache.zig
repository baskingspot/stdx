const std = @import("std");
const testing = std.testing;

const lru = @import("stdx").lru;

const Cache = lru.String(u32, 2);

test "keep the two most recent" {
    var cache: Cache = .empty;
    _ = cache.put("a", 1);
    _ = cache.put("b", 2);

    try testing.expectEqual(@as(u32, 1), cache.get("a").?.*);
    const result = cache.put("c", 3);
    try testing.expectEqualStrings("b", result.evicted.?.key);
    try testing.expectEqual(@as(u32, 2), result.evicted.?.value);
    try testing.expect(!cache.contains("b"));

    var it = cache.iterator();
    try testing.expectEqualStrings("c", it.next().?.key);
    try testing.expectEqualStrings("a", it.next().?.key);
    try testing.expect(it.next() == null);
}
