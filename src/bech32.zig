//! Bech32 (BIP173) for checksummed key strings.
//!
//! age writes its recipients and identities in Bech32: `age1...`,
//! `AGE-SECRET-KEY-1...`, and the `age1pq`, `age1tag`, and `age1tagpq` HRPs.
//! The six-character BCH checksum covers the HRP and the data, so a typo is
//! rejected before any crypto runs, and the HRP names the key type.
//!
//! The rules are BIP173 without the 90-character limit. There is no length
//! cap on the HRP or the data part. The checksum is always computed over the
//! lowercase form. A decoder accepts an all-lowercase or an all-uppercase
//! string, never a mixed-case one. An encoder follows the case of the HRP: a
//! lowercase HRP writes lowercase, and an uppercase HRP writes uppercase,
//! which is how an age identity stays uppercase.
//!
//! `encode` and `decode` convert between bytes and the 5-bit data part with
//! the BIP173 padding rule. `encodeWords` and `decodeWords` expose the 5-bit
//! values directly for a format that defines its own data layout. Every
//! function works on caller-owned buffers and allocates nothing.

const std = @import("std");
const ascii = std.ascii;
const assert = std.debug.assert;
const testing = std.testing;

/// The Bech32 alphabet: 32 symbols, excluding `1`, `b`, `i`, and `o`.
pub const alphabet = "qpzry9x8gf2tvdw0s3jn54khce6mua7l".*;

/// The uppercase form of `alphabet`, for an uppercase HRP.
const alphabet_upper = "QPZRY9X8GF2TVDW0S3JN54KHCE6MUA7L".*;

/// Sentinel for a byte that is not in the alphabet.
const invalid: u8 = 0xFF;

/// Byte to 5-bit value, or `invalid`. Both cases map to the same value: a
/// decoder checks for mixed case before it indexes this table.
const decode_table: [256]u8 = blk: {
    var table: [256]u8 = @splat(invalid);
    for (alphabet, 0..) |c, i| {
        table[c] = @intCast(i);
        table[ascii.toUpper(c)] = @intCast(i);
    }
    break :blk table;
};

/// The BCH generator constants from BIP173.
const generators = [5]u32{ 0x3b6a57b2, 0x26508e6d, 0x1ea119fa, 0x3d4233dd, 0x2a1462b3 };

/// XOR of the generators selected by a 5-bit top value. One lookup replaces
/// the five conditionals in the BIP173 polymod step.
const generator_table: [32]u32 = blk: {
    var table: [32]u32 = @splat(0);
    for (0..32) |mask| {
        var value: u32 = 0;
        for (0..5) |i| {
            if ((mask >> i) & 1 != 0) value ^= generators[i];
        }
        table[mask] = value;
    }
    break :blk table;
};

/// Errors returned by the Bech32 codec.
pub const Error = error{
    /// The human-readable part is empty or contains a byte outside the
    /// printable US-ASCII range 33..126.
    InvalidHrp,
    /// The string has no `1` separator between the HRP and the data.
    MissingSeparator,
    /// The string mixes uppercase and lowercase letters.
    MixedCase,
    /// A data character is not in the Bech32 alphabet.
    InvalidCharacter,
    /// The data part is shorter than the six checksum characters.
    InvalidLength,
    /// The checksum does not match the HRP and the data.
    InvalidChecksum,
    /// The 5-bit data does not end on a byte boundary with zero padding, or
    /// it leaves more than four padding bits.
    InvalidPadding,
    /// A value passed to `encodeWords` is greater than 31.
    InvalidValue,
    /// A destination buffer is too small.
    NoSpaceLeft,
};

/// The HRP and decoded data of a Bech32 string. `hrp` preserves the case of
/// the input, and both slices borrow the caller's destination buffers.
pub const Decoded = struct {
    hrp: []const u8,
    data: []const u8,
};

/// The byte count `encode` writes for an `hrp_len`-byte HRP and `data_len`
/// payload bytes.
pub fn encodedLen(hrp_len: usize, data_len: usize) usize {
    return hrp_len + 1 + byteWordCount(data_len) + 6;
}

/// The byte count `encodeWords` writes for an `hrp_len`-byte HRP and
/// `word_len` 5-bit values.
pub fn encodedWordsLen(hrp_len: usize, word_len: usize) usize {
    return hrp_len + 1 + word_len + 6;
}

/// The largest byte count `decode` can write for a `source_len`-byte string.
/// The shortest valid prefix is a one-byte HRP, the separator, and the six
/// checksum characters.
pub fn decodedUpperBound(source_len: usize) usize {
    return (source_len -| 8) * 5 / 8;
}

/// Encode `data` bytes with `hrp` into `dest` and return the string written.
/// `dest.len` must be at least `encodedLen(hrp.len, data.len)`.
///
/// The output follows the case of the HRP: a lowercase HRP writes a
/// lowercase string, and an uppercase HRP writes an uppercase string. A
/// mixed-case HRP is `error.MixedCase`. The checksum is computed over the
/// lowercase form.
pub fn encode(dest: []u8, hrp: []const u8, data: []const u8) Error![]u8 {
    return encodeImpl(.bytes, dest, hrp, data);
}

/// Decode `source` into its HRP and payload bytes. `hrp_dest` receives the
/// HRP and `data_dest` receives the bytes. The returned slices borrow the
/// destination buffers.
///
/// The input may be all lowercase or all uppercase, never mixed case. The
/// data part must be a canonical byte encoding: the leftover bits of the
/// final 5-bit group are zero and at most four bits long.
pub fn decode(hrp_dest: []u8, data_dest: []u8, source: []const u8) Error!Decoded {
    return decodeImpl(.bytes, hrp_dest, data_dest, source);
}

/// Encode 5-bit `words` with `hrp` into `dest` and return the string written.
/// Each byte of `words` must be in 0..31, or the call returns
/// `error.InvalidValue`. `dest.len` must be at least
/// `encodedWordsLen(hrp.len, words.len)`.
pub fn encodeWords(dest: []u8, hrp: []const u8, words: []const u8) Error![]u8 {
    return encodeImpl(.words, dest, hrp, words);
}

/// Decode `source` into its HRP and 5-bit data values. The checksum is
/// checked and left out of the returned data. `hrp_dest` receives the HRP and
/// `words_dest` receives one value in 0..31 per byte. The returned slices
/// borrow the destination buffers.
///
/// The 5-bit values are returned as written. This layer does not check the
/// byte padding rule; use `decode` for a byte payload.
pub fn decodeWords(hrp_dest: []u8, words_dest: []u8, source: []const u8) Error!Decoded {
    return decodeImpl(.words, hrp_dest, words_dest, source);
}

const SourceKind = enum { bytes, words };
const OutputKind = enum { bytes, words };

fn encodeImpl(
    comptime source_kind: SourceKind,
    dest: []u8,
    hrp: []const u8,
    data: []const u8,
) Error![]u8 {
    if (hrp.len == 0) return error.InvalidHrp;
    var has_upper = false;
    var has_lower = false;
    for (hrp) |c| {
        if (c < 33 or c > 126) return error.InvalidHrp;
        if (ascii.isUpper(c)) has_upper = true;
        if (ascii.isLower(c)) has_lower = true;
    }
    if (has_upper and has_lower) return error.MixedCase;
    const uppercase = has_upper;
    const chars = if (uppercase) alphabet_upper else alphabet;

    const word_count: usize = switch (source_kind) {
        .bytes => byteWordCount(data.len),
        .words => blk: {
            for (data) |word| {
                if (word > 31) return error.InvalidValue;
            }
            break :blk data.len;
        },
    };
    const out_len = hrp.len + 1 + word_count + 6;
    if (dest.len < out_len) return error.NoSpaceLeft;

    @memcpy(dest[0..hrp.len], hrp);
    dest[hrp.len] = '1';

    var chk: u32 = 1;
    for (hrp) |c| chk = polymodStep(chk, ascii.toLower(c) >> 5);
    chk = polymodStep(chk, 0);
    for (hrp) |c| chk = polymodStep(chk, ascii.toLower(c) & 31);

    var out: usize = hrp.len + 1;
    switch (source_kind) {
        .bytes => {
            var acc: u32 = 0;
            var bits: u4 = 0;
            for (data) |byte| {
                acc = (acc << 8) | byte;
                bits += 8;
                while (bits >= 5) {
                    bits -= 5;
                    const word: u8 = @intCast((acc >> @as(u5, bits)) & 31);
                    acc &= (@as(u32, 1) << @as(u5, bits)) - 1;
                    chk = polymodStep(chk, word);
                    dest[out] = chars[word];
                    out += 1;
                }
            }
            if (bits > 0) {
                const word: u8 = @intCast((acc << @as(u5, 5 - bits)) & 31);
                chk = polymodStep(chk, word);
                dest[out] = chars[word];
                out += 1;
            }
        },
        .words => {
            for (data) |word| {
                chk = polymodStep(chk, word);
                dest[out] = chars[word];
                out += 1;
            }
        },
    }

    for (0..6) |_| chk = polymodStep(chk, 0);
    const mod = chk ^ 1;
    for (0..6) |i| {
        const shift: u5 = @intCast(5 * (5 - i));
        const word: u8 = @intCast((mod >> shift) & 31);
        dest[out] = chars[word];
        out += 1;
    }
    assert(out == out_len);
    return dest[0..out_len];
}

fn decodeImpl(
    comptime output_kind: OutputKind,
    hrp_dest: []u8,
    data_dest: []u8,
    source: []const u8,
) Error!Decoded {
    var last_sep: ?usize = null;
    var has_upper = false;
    var has_lower = false;
    for (source, 0..) |c, i| {
        if (c == '1') last_sep = i;
        if (ascii.isUpper(c)) has_upper = true;
        if (ascii.isLower(c)) has_lower = true;
    }
    if (has_upper and has_lower) return error.MixedCase;

    const sep = last_sep orelse return error.MissingSeparator;
    if (sep == 0) return error.InvalidHrp;
    const hrp = source[0..sep];
    for (hrp) |c| {
        if (c < 33 or c > 126) return error.InvalidHrp;
    }

    const data_part = source[sep + 1 ..];
    if (data_part.len < 6) return error.InvalidLength;
    const word_count = data_part.len - 6;
    const out_len: usize = switch (output_kind) {
        .bytes => word_count * 5 / 8,
        .words => word_count,
    };
    if (hrp_dest.len < hrp.len or data_dest.len < out_len) return error.NoSpaceLeft;

    var chk: u32 = 1;
    for (hrp) |c| {
        const folded = if (has_upper) ascii.toLower(c) else c;
        chk = polymodStep(chk, folded >> 5);
    }
    chk = polymodStep(chk, 0);
    for (hrp) |c| {
        const folded = if (has_upper) ascii.toLower(c) else c;
        chk = polymodStep(chk, folded & 31);
    }

    var written: usize = 0;
    var acc: u32 = 0;
    var bits: u4 = 0;
    for (data_part[0..word_count]) |c| {
        const value = decode_table[c];
        if (value == invalid) return error.InvalidCharacter;
        chk = polymodStep(chk, value);
        switch (output_kind) {
            .words => {
                data_dest[written] = value;
                written += 1;
            },
            .bytes => {
                acc = (acc << 5) | @as(u32, value);
                bits += 5;
                if (bits >= 8) {
                    bits -= 8;
                    data_dest[written] = @intCast(acc >> @as(u5, bits));
                    written += 1;
                    acc &= (@as(u32, 1) << @as(u5, bits)) - 1;
                }
            },
        }
    }
    for (data_part[word_count..]) |c| {
        const value = decode_table[c];
        if (value == invalid) return error.InvalidCharacter;
        chk = polymodStep(chk, value);
    }
    if (chk != 1) return error.InvalidChecksum;
    if (output_kind == .bytes) {
        if (bits >= 5) return error.InvalidPadding;
        if (acc != 0) return error.InvalidPadding;
    }
    assert(written == out_len);
    @memcpy(hrp_dest[0..hrp.len], hrp);
    return .{ .hrp = hrp_dest[0..hrp.len], .data = data_dest[0..out_len] };
}

/// Number of 5-bit words needed to encode `byte_len` bytes with zero
/// padding.
fn byteWordCount(byte_len: usize) usize {
    return (byte_len * 8 + 4) / 5;
}

/// Advance the Bech32 BCH checksum by one value.
fn polymodStep(chk: u32, value: u8) u32 {
    const top: u5 = @truncate(chk >> 25);
    return ((chk & 0x01ff_ffff) << 5) ^ generator_table[top] ^ @as(u32, value);
}

const long_vector =
    "long10pu8s7rc0pu8s7rc0pu8s7rc0pu8s7rc0pu8s7rc0pu8s7rc0pu8s7rc0pu8s7rc0pu8s7rc0pu" ++
    "8s7rc0pu8s7rc0pu8s7rc0pu8s7rc0pu8s7rc0pu8s7rc0pu8s7rc0pu8s7rc0pu8s7rc0pu8s7rc0pu" ++
    "8s7rc0pu8s7rc0pu8s7rc0pu8s7rc0pu8s7rc0pu8s7rc0pu8s7rc0pu8s7rc0pu8s7rc0pu8s7rc0pu" ++
    "8s7rc0pu8s7rc0pu8s7rc0pu8s7rc0pu8s7rc0pu8s7rc0pu8s7rc0pu8s7rc0pu8s7rc0pu8s7rc0pu" ++
    "8s7rc0pu8s7rc0pu8s7rc0pu8s7rc0pu8s7rc0pu8s7rc0pu8s7rc0pu8s7rc0pu8s7rc0pu8s7rc0pu" ++
    "8s7rc0pu8s7rc0pu8s7rc0pu8s7rc0pu8s7rc0pu8s7rc0pu8s7rc0pu8s7rc0pu8s7rc0pu8s7rc0pu" ++
    "8s7rc0pu8s7rc0pu8s7rc0pu8s7rc0pu8s7rc0pu8s7rc0pu8s7rc0pu8s7rc0pu8s7rc0pu8s7rc0pu" ++
    "8s7rc0pu8s7rc0pu8s7rc0pu8s7rc0pu8s7rc0pu8s7rc0pu8s7rc0pu8s7rc0pu8s7rc0pu8s7rc0pu" ++
    "8s7rc0pu8s7rc0pu8s7rc0pu8s7rc0pu8s7rc0pu8s7rc0pu8s7rc0pu8s7rc0pu8s7rc0pu8s7rc0pu" ++
    "8s7rc0pu8s7rc0pu8s7rc0pu8s7rc0pu8s7rc0pu8s7rc0pu8s7rc0pu8s7rc0pu8s7rc0pu8s7rc0pu" ++
    "8s7rc0pu8s7rc0pu8s7rc0pu8s7rc0pu8s7rc0pu8s7rc0pu8s7rc0pu8s7rc0pu8s7rc0pu8s7rc0pu" ++
    "8s7rc0pu8s7rc0pu8s7rc0pu8s7rc0pu8s7rc0pu8s7rc0pu8s7rc0pu8s7rc0pu8s7rc0pu8s7rc0pu" ++
    "8s7rc0pu8s7rc0pu8s7rc0pu8s7rc0pu8s7rc0pu8s7rc0pu8s7rc0pu8s7rc0pu8s7rc0pu8s7rc0pu" ++
    "8s7rc0pu8s7rc0pu8s7rc0pu8s7rc0pu8s7rc0pu8s7rc0pu8s7rc0pu8s7rc0pu8s7rc0pu8s7rc0pu" ++
    "8s7rc0pu8s7rc0pu8s7rc0pu8s7rc0pu8s7rc0pu8s7rc0pu8s7rc0pu8s7rc0pu8s7rc0pu8s7rc0pu" ++
    "8s7rc0pu8s7rc0pu8s7rc0pu8s7rc0pu8s7rc0pu8s7rc0pu8s7rc0pu8s7rc0pu8s7rc0pu8s7rc0pu" ++
    "8s7rc0pu8s7rc0pu8s7rc0pu8s7rc0pu8s7rc0pu8s7rc0pu8s7rc0pu8s7rc0pu8s7rc0pu8s7rc0pu" ++
    "8s7rc0pu8s7rc0pu8s7rc0pu8s7rc0pu8s7rc0pu8s7rc0pu8s7rc0pu8s7rc0pu8s7rc0pu8s7rc0pu" ++
    "8s7rc0pu8s7rc0pu8s7rc0pu8s7rc0pu8s7rc0pu8s7rc0pu8s7rc0pu8s7rc0pu8s7rc0pu8s7rc0pu" ++
    "8s7rc0pu8s7rc0pu8s7rc0pu8s7rc0pu8s7rc0pu8s7rc0pu8s7rc0pu8s7rc0pu8s7rc0pu8s7rc0pu" ++
    "8s7rc0pu8s7rc0pu8s7rc0pu8s7rc0pu8s7rc0pu8s7qfcsvr0";

const vector_hrp83 =
    "an83characterlonghumanreadablepartthatcontainsthenumber1andt" ++
    "heexcludedcharactersbio1tt5tgs";

const vector_zeros =
    "11qqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqq" ++
    "qqqqqqqqqqqqqqqqqqqqqqqqc8247j";

const vector_hrp84 =
    "an84characterslonghumanreadablepartthatcontainsthenumber1and" ++
    "theexcludedcharactersbio1569pvx";

const invalid_bad_checksum =
    "split1checkupstagehandshakeupstreamerranterredcaperred2y9e2w";

const invalid_space_hrp =
    "s lit1checkupstagehandshakeupstreamerranterredcaperredp8hs2p";

const invalid_del_hrp =
    "spl\x7ft1checkupstagehandshakeupstreamerranterredcaperred2y9e3w";

const invalid_mixed_case =
    "tb1qrp33g0q5c5txsp9arysrx4k6zdkfs4nce4xj0gdcccefvpysxf3q0sL5" ++
    "k7";

const invalid_padding =
    "tb1qrp33g0q5c5txsp9arysrx4k6zdkfs4nce4xj0gdcccefvpysxf3pjxtp" ++
    "tv";

test "valid vectors: BIP173 and the long age cases" {
    // The long vectors include an 84-character HRP (91 characters total)
    // and a 1024-byte payload (1650 characters total), both past the
    // BIP173 90-character limit.
    const vectors = [_][]const u8{
        "A12UEL5L",
        "a12uel5l",
        vector_hrp83,
        "abcdef1qpzry9x8gf2tvdw0s3jn54khce6mua7lmqqqxw",
        vector_zeros,
        "split1checkupstagehandshakeupstreamerranterredcaperred2y9e3w",
        "?1ezyfcl",
        vector_hrp84,
        long_vector,
    };
    var hrp_buf: [2048]u8 = undefined;
    var data_buf: [2048]u8 = undefined;
    var out_buf: [2048]u8 = undefined;
    for (vectors) |source| {
        const decoded = try decode(&hrp_buf, &data_buf, source);
        const encoded = try encode(&out_buf, decoded.hrp, decoded.data);
        try testing.expectEqualStrings(source, encoded);
    }
}

test "invalid vectors: each error names the failure" {
    const cases = [_]struct { source: []const u8, expected: Error }{
        .{ .source = "\x201nwldj5", .expected = error.InvalidHrp },
        .{ .source = "\x7f1axkwrx", .expected = error.InvalidHrp },
        .{ .source = "\x801eym55h", .expected = error.InvalidHrp },
        .{ .source = "pzry9x0s0muk", .expected = error.MissingSeparator },
        .{ .source = "1pzry9x0s0muk", .expected = error.InvalidHrp },
        .{ .source = "x1b4n0q5v", .expected = error.InvalidCharacter },
        .{ .source = "li1dgmt3", .expected = error.InvalidLength },
        .{ .source = "de1lg7wt\xff", .expected = error.InvalidCharacter },
        .{ .source = "A1G7SGD8", .expected = error.InvalidChecksum },
        .{ .source = "10a06t8", .expected = error.InvalidHrp },
        .{ .source = "1qzzfhee", .expected = error.InvalidHrp },
        .{ .source = invalid_bad_checksum, .expected = error.InvalidChecksum },
        .{ .source = invalid_space_hrp, .expected = error.InvalidHrp },
        .{ .source = "split1cheo2y9e2w", .expected = error.InvalidCharacter },
        .{ .source = "split1a2y9w", .expected = error.InvalidLength },
        .{ .source = invalid_del_hrp, .expected = error.InvalidHrp },
        .{ .source = invalid_mixed_case, .expected = error.MixedCase },
        .{ .source = invalid_padding, .expected = error.InvalidPadding },
    };
    var hrp_buf: [256]u8 = undefined;
    var data_buf: [256]u8 = undefined;
    for (cases) |case| {
        try testing.expectError(case.expected, decode(&hrp_buf, &data_buf, case.source));
    }
}

test "round-trip: every byte length" {
    var payload: [128]u8 = undefined;
    for (&payload, 0..) |*byte, i| byte.* = @truncate(i *% 197 +% 31);
    var encoded_buf: [256]u8 = undefined;
    var upper_buf: [256]u8 = undefined;
    var hrp_buf: [16]u8 = undefined;
    var decoded_buf: [128]u8 = undefined;
    for (0..payload.len + 1) |len| {
        const source = payload[0..len];
        const encoded = try encode(&encoded_buf, "age", source);
        try testing.expectEqual(encodedLen(3, len), encoded.len);
        try testing.expect(decodedUpperBound(encoded.len) >= len);
        const decoded = try decode(&hrp_buf, &decoded_buf, encoded);
        try testing.expectEqualStrings("age", decoded.hrp);
        try testing.expectEqualSlices(u8, source, decoded.data);

        const upper = try encode(&upper_buf, "AGE", source);
        try testing.expectEqual(encoded.len, upper.len);
        for (encoded, upper) |lower_byte, upper_byte| {
            try testing.expectEqual(ascii.toUpper(lower_byte), upper_byte);
        }
        const upper_decoded = try decode(&hrp_buf, &decoded_buf, upper);
        try testing.expectEqualStrings("AGE", upper_decoded.hrp);
        try testing.expectEqualSlices(u8, source, upper_decoded.data);
    }
}

test "known answer: age recipient and identity" {
    var key: [32]u8 = undefined;
    for (&key, 0..) |*byte, i| byte.* = @intCast(i);
    var buf: [128]u8 = undefined;

    const recipient = try encode(&buf, "age", &key);
    try testing.expectEqualStrings(
        "age1qqqsyqcyq5rqwzqfpg9scrgwpugpzysnzs23v9ccrydpk8qarc0savhh7m",
        recipient,
    );

    const identity = try encode(&buf, "AGE-SECRET-KEY-", &key);
    try testing.expectEqualStrings(
        "AGE-SECRET-KEY-1QQQSYQCYQ5RQWZQFPG9SCRGWPUGPZYSNZS23V9CCRYDPK8QARC0SWRYDWG",
        identity,
    );

    var hrp_buf: [32]u8 = undefined;
    var out_key: [32]u8 = undefined;
    const decoded = try decode(&hrp_buf, &out_key, identity);
    try testing.expectEqualStrings("AGE-SECRET-KEY-", decoded.hrp);
    try testing.expectEqualSlices(u8, &key, decoded.data);
}

test "encodeWords and decodeWords agree with the byte form" {
    const bytes = [_]u8{ 0xDE, 0xAD, 0xBE, 0xEF, 0x00, 0x11, 0x22 };
    var words_buf: [16]u8 = undefined;
    const word_count = bytesToWords(&words_buf, &bytes);

    var encoded_bytes: [128]u8 = undefined;
    var encoded_words: [128]u8 = undefined;
    const byte_form = try encode(&encoded_bytes, "age1pq", &bytes);
    const word_form = try encodeWords(&encoded_words, "age1pq", words_buf[0..word_count]);
    try testing.expectEqualStrings(byte_form, word_form);
    try testing.expectEqual(encodedLen(7, bytes.len), encodedWordsLen(7, word_count));

    var hrp_buf: [16]u8 = undefined;
    var word_out: [16]u8 = undefined;
    var byte_out: [16]u8 = undefined;
    const decoded_words = try decodeWords(&hrp_buf, &word_out, byte_form);
    try testing.expectEqualStrings("age1pq", decoded_words.hrp);
    try testing.expectEqualSlices(u8, words_buf[0..word_count], decoded_words.data);
    const decoded_bytes = try decode(&hrp_buf, &byte_out, byte_form);
    try testing.expectEqualStrings("age1pq", decoded_bytes.hrp);
    try testing.expectEqualSlices(u8, &bytes, decoded_bytes.data);
}

test "decodeWords keeps 5-bit data that the byte form rejects" {
    var buf: [64]u8 = undefined;
    var hrp_buf: [16]u8 = undefined;
    var words_out: [8]u8 = undefined;
    var bytes_out: [8]u8 = undefined;

    const one = try encodeWords(&buf, "x", &.{1});
    const decoded = try decodeWords(&hrp_buf, &words_out, one);
    try testing.expectEqualSlices(u8, &.{1}, decoded.data);
    try testing.expectError(error.InvalidPadding, decode(&hrp_buf, &bytes_out, one));

    const nonzero = try encodeWords(&buf, "x", &.{ 1, 1 });
    const decoded_nonzero = try decodeWords(&hrp_buf, &words_out, nonzero);
    try testing.expectEqualSlices(u8, &.{ 1, 1 }, decoded_nonzero.data);
    try testing.expectError(error.InvalidPadding, decode(&hrp_buf, &bytes_out, nonzero));
}

test "hrp validation and case" {
    var buf: [128]u8 = undefined;
    try testing.expectError(error.InvalidHrp, encode(&buf, "", &.{}));
    try testing.expectError(error.InvalidHrp, encode(&buf, "a b", &.{}));
    try testing.expectError(error.InvalidHrp, encode(&buf, "a\x7fb", &.{}));
    try testing.expectError(error.MixedCase, encode(&buf, "Age", &.{}));

    try testing.expectError(error.MissingSeparator, decode(&buf, &buf, ""));
    try testing.expectError(error.MissingSeparator, decode(&buf, &buf, "age"));
    try testing.expectError(error.InvalidHrp, decode(&buf, &buf, "1"));
    try testing.expectError(error.InvalidLength, decode(&buf, &buf, "age1"));

    // An uppercase HRP emits uppercase data and checksum, and decodes back
    // to the original HRP case.
    const key = [_]u8{ 0x01, 0x02, 0x03 };
    var upper_buf: [64]u8 = undefined;
    const upper = try encode(&upper_buf, "AGE1PQ", &key);
    try testing.expectEqualStrings("AGE1PQ1", upper[0..7]);
    for (upper) |c| try testing.expect(!ascii.isLower(c));
    var hrp_buf: [16]u8 = undefined;
    var out_key: [8]u8 = undefined;
    const decoded = try decode(&hrp_buf, &out_key, upper);
    try testing.expectEqualStrings("AGE1PQ", decoded.hrp);
    try testing.expectEqualSlices(u8, &key, decoded.data);
}

test "checksum catches a single changed character" {
    var buf: [128]u8 = undefined;
    var hrp_buf: [16]u8 = undefined;
    var data_buf: [32]u8 = undefined;
    const key = [_]u8{ 0xAA, 0xBB, 0xCC, 0xDD };
    const encoded = try encode(&buf, "age", &key);
    var changed: [128]u8 = undefined;
    @memcpy(changed[0..encoded.len], encoded);
    for ([_]usize{ encoded.len - 1, encoded.len / 2, 4 }) |index| {
        const original = changed[index];
        changed[index] = if (original == 'q') 'p' else 'q';
        try testing.expectError(
            error.InvalidChecksum,
            decode(&hrp_buf, &data_buf, changed[0..encoded.len]),
        );
        changed[index] = original;
    }
}

test "destinations that are too small" {
    var small: [4]u8 = undefined;
    try testing.expectError(error.NoSpaceLeft, encode(&small, "age", &.{ 1, 2, 3 }));

    var buf: [128]u8 = undefined;
    const encoded = try encode(&buf, "age", &.{ 1, 2, 3 });
    var hrp_small: [2]u8 = undefined;
    var data_buf: [8]u8 = undefined;
    try testing.expectError(error.NoSpaceLeft, decode(&hrp_small, &data_buf, encoded));
    var hrp_buf: [8]u8 = undefined;
    var data_small: [2]u8 = undefined;
    try testing.expectError(error.NoSpaceLeft, decode(&hrp_buf, &data_small, encoded));
}

test "invalid word value" {
    var buf: [64]u8 = undefined;
    try testing.expectError(error.InvalidValue, encodeWords(&buf, "age", &.{32}));
    try testing.expectError(error.InvalidValue, encodeWords(&buf, "age", &.{ 0, 255 }));
}

test {
    testing.refAllDecls(@This());
}

/// Test-only conversion from bytes to 5-bit groups, MSB-first with zero
/// padding, to hand-compose the expected word list.
fn bytesToWords(dest: []u8, bytes: []const u8) usize {
    var acc: u32 = 0;
    var bits: u4 = 0;
    var out: usize = 0;
    for (bytes) |byte| {
        acc = (acc << 8) | byte;
        bits += 8;
        while (bits >= 5) {
            bits -= 5;
            dest[out] = @intCast((acc >> @as(u5, bits)) & 31);
            out += 1;
            acc &= (@as(u32, 1) << @as(u5, bits)) - 1;
        }
    }
    if (bits > 0) {
        dest[out] = @intCast((acc << @as(u5, 5 - bits)) & 31);
        out += 1;
    }
    return out;
}
