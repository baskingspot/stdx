const std = @import("std");

const ct = @import("stdx").ct;

// A token check returns a mask, not a bool. The bytes from the wire are
// secret; classify marks them for the Valgrind memcheck lane. The select is
// bitwise, and declassify is the one place the result becomes a branch.
test "check a token without a branch" {
    const stored: [32]u8 = @splat(0xa5);
    var sent: [32]u8 = @splat(0xa5);

    ct.classify(&sent);
    const equal = ct.eq(&stored, &sent);
    var allow = ct.select(equal, @as(u8, 1), @as(u8, 0));
    ct.declassify(&sent);
    ct.declassify(&allow);

    try std.testing.expectEqual(@as(u8, 1), allow);
}
