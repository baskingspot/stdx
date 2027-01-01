const std = @import("std");
const testing = std.testing;

const bech32 = @import("stdx").bech32;

// A key string carries bytes with the key type in the human-readable
// prefix. The checksum rejects a typo before the bytes reach a cipher.
test "a key round-trips through its string" {
    const key = [_]u8{ 0xDE, 0xAD, 0xBE, 0xEF, 0x00, 0x11, 0x22, 0x33 };
    var buf: [128]u8 = undefined;
    const text = try bech32.encode(&buf, "age", &key);
    try testing.expectStringStartsWith(text, "age1");

    var hrp_buf: [16]u8 = undefined;
    var decoded_key: [key.len]u8 = undefined;
    const decoded = try bech32.decode(&hrp_buf, &decoded_key, text);
    try testing.expectEqualStrings("age", decoded.hrp);
    try testing.expectEqualSlices(u8, &key, decoded.data);
}

// An uppercase HRP writes an uppercase string, which is how age spells an
// identity. A decoder accepts either case but rejects a mix.
test "an uppercase HRP writes an uppercase string" {
    const key = [_]u8{ 0xDE, 0xAD, 0xBE, 0xEF };
    var buf: [128]u8 = undefined;
    const text = try bech32.encode(&buf, "AGE-SECRET-KEY-", &key);
    try testing.expectStringStartsWith(text, "AGE-SECRET-KEY-1");

    var hrp_buf: [32]u8 = undefined;
    var decoded_key: [key.len]u8 = undefined;
    const decoded = try bech32.decode(&hrp_buf, &decoded_key, text);
    try testing.expectEqualStrings("AGE-SECRET-KEY-", decoded.hrp);
    try testing.expectEqualSlices(u8, &key, decoded.data);
}

// A checksum mismatch is rejected before the caller reads the bytes.
test "a typo is rejected" {
    var buf: [128]u8 = undefined;
    const text = try bech32.encode(&buf, "age", &.{0x01});
    var broken: [128]u8 = undefined;
    @memcpy(broken[0..text.len], text);
    broken[text.len - 1] = if (broken[text.len - 1] == 'q') 'p' else 'q';

    var hrp_buf: [16]u8 = undefined;
    var key: [1]u8 = undefined;
    try testing.expectError(
        error.InvalidChecksum,
        bech32.decode(&hrp_buf, &key, broken[0..text.len]),
    );
}
