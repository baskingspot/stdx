const std = @import("std");

const hash = @import("stdx").hash;
const xxhash3_128 = hash.XxHash3_128;

// The digest is one u128: low64 in the low bits and high64 in the high bits.
test "a checksum splits into libxxhash's two halves" {
    const digest = xxhash3_128.hash(0, "Hello, world!");
    const low: u64 = @truncate(digest);
    const high: u64 = @truncate(digest >> 64);

    try std.testing.expectEqual(@as(u64, 0xbb5ca743b534f2fa), low);
    try std.testing.expectEqual(@as(u64, 0xade2b2886b80787b), high);
}

// A stored checksum carries its seed; seed 0 is upstream's unseeded XXH3-128.
test "the seed is part of the checksum" {
    try std.testing.expectEqual(
        @as(u128, 0x99aa06d3014798d86001c324468d497f),
        xxhash3_128.hash(0, ""),
    );
    try std.testing.expect(xxhash3_128.hash(1, "payload") != xxhash3_128.hash(0, "payload"));
}
