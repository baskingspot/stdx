const std = @import("std");
const testing = std.testing;

const base32 = @import("stdx").base32;

// A 32-byte digest becomes 52 uppercase symbols with the unpadded RFC 4648
// section 6 codec.
test "unpadded RFC 4648 text round-trips at any byte length" {
    var digest: [32]u8 = undefined;
    for (&digest, 0..) |*byte, index| byte.* = @intCast(index);

    var text_buf: [base32.rfc4648.encodedLen(digest.len)]u8 = undefined;
    const text = try base32.rfc4648.encode(&text_buf, &digest);
    try testing.expectEqual(@as(usize, 52), text.len);

    var bytes_buf: [digest.len]u8 = undefined;
    const decoded = try base32.rfc4648.decode(&bytes_buf, text);
    try testing.expectEqualSlices(u8, &digest, decoded);
}

// Decode is the validation: an impossible length, a bad symbol, and nonzero
// unused bits in the last symbol each have a distinct error.
test "a decode validates length, symbols, and unused bits" {
    var out: [1]u8 = undefined;
    try testing.expectError(error.InvalidLength, base32.rfc4648.decode(&out, "MZX"));
    try testing.expectError(error.InvalidSymbol, base32.rfc4648.decode(&out, "mY"));
    try testing.expectError(error.InvalidPadding, base32.rfc4648.decode(&out, "MZ"));
}
