const std = @import("std");
const testing = std.testing;

const sentinel = @import("stdx").sentinel;

// One word, with maxInt(u32) as the absent value.
const OptionalU32 = sentinel.Optional(u32, std.math.maxInt(u32));

test "an optional value keeps the size of its type" {
    try testing.expectEqual(@as(usize, 4), @sizeOf(OptionalU32));
    try testing.expectEqual(@as(usize, 4), @alignOf(OptionalU32));

    const absent: OptionalU32 = .none;
    try testing.expectEqual(@as(?u32, null), absent.get());

    const present: OptionalU32 = .init(42);
    try testing.expectEqual(@as(?u32, 42), present.get());

    const highest: OptionalU32 = .init(std.math.maxInt(u32) - 1);
    try testing.expectEqual(@as(?u32, std.math.maxInt(u32) - 1), highest.get());
}

test "a float sentinel compares by bit pattern" {
    const OptionalFloat = sentinel.Optional(f64, std.math.nan(f64));
    try testing.expect(OptionalFloat.none.get() == null);
    try testing.expectEqual(@as(?f64, 1.5), OptionalFloat.init(1.5).get());
}

test "a struct sentinel keeps the struct's layout" {
    const Id = struct { generation: u32, slot: u32 };
    const OptionalId = sentinel.Optional(Id, .{ .generation = 0, .slot = 0 });

    try testing.expectEqual(@as(usize, @sizeOf(Id)), @sizeOf(OptionalId));
    const id: OptionalId = .init(.{ .generation = 3, .slot = 7 });
    try testing.expectEqual(@as(u32, 7), id.get().?.slot);
}
