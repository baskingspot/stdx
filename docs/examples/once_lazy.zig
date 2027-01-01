const std = @import("std");
const testing = std.testing;

const once = @import("stdx").once;

var calls: u32 = 0;

fn load() u32 {
    calls += 1;
    return 42;
}

test "lazy" {
    var lazy: once.Lazy(u32, load) = .empty;
    try testing.expectEqual(@as(u32, 42), lazy.get().*);
    try testing.expectEqual(@as(u32, 42), lazy.get().*);
    try testing.expectEqual(@as(u32, 1), calls);
    try testing.expect(lazy.isInitialized());
}

fn initWith(ctx: *u32) u32 {
    ctx.* += 1;
    return 7;
}

test "sync cell" {
    var cell: once.SyncCell(u32) = .empty;
    try testing.expectEqual(@as(?*u32, null), cell.get());

    var init_calls: u32 = 0;
    const value = try cell.getOrInit(testing.io, &init_calls, initWith);
    try testing.expectEqual(@as(u32, 7), value.*);
    try testing.expectEqual(@as(u32, 1), init_calls);
    try testing.expectError(error.AlreadySet, cell.set(testing.io, 9));
}
