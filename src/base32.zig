//! Base32 codecs: Crockford for fixed-shape machine tokens, and unpadded
//! RFC 4648 section 6 for arbitrary byte lengths.
//!
//! The module-level `encode` and `decode` are the fixed-shape Crockford
//! codec. A token on the wire is exactly `8 * N / 5` Crockford symbols
//! carrying `N` bytes (`N` a multiple of 5), so the token round-trips to a
//! fixed-size binary key — smaller records, fixed-size equality instead
//! of a string compare, and the decode itself is the validation:
//! anything that fails to decode is garbage, no separate check.
//!
//! Machine-generated and strictly lowercase on the wire: encode emits
//! the lowercase Crockford alphabet (32 symbols, excluding `i`, `l`,
//! `o`, `u` — unambiguous when read aloud), and decode rejects
//! everything outside it — uppercase letters and the excluded letters
//! all fail. No case folding, no `O`/`I`/`L` aliases: an alias table
//! would make two spellings one token, which is exactly what a
//! stable-token scheme must not do.
//!
//! `rfc4648` is the separate unpadded codec for the RFC 4648 section 6
//! alphabet (`A`-`Z`, `2`-`7`) at any byte length. It takes caller-owned
//! buffers, rejects non-canonical trailing bits, and uses NEON kernels on
//! aarch64 and AVX2 kernels on x86-64 builds whose target CPU has AVX2.
//!
//! Both codecs are allocation-free, MSB-first, and have no padding path.

const std = @import("std");
const assert = std.debug.assert;
const mem = std.mem;
const Target = std.Target;
const testing = std.testing;
const builtin = @import("builtin");

/// Lowercase Crockford base32 alphabet: 32 symbols, excludes `i`, `l`,
/// `o`, `u`.
const alphabet = "0123456789abcdefghjkmnpqrstvwxyz";

/// Sentinel for a byte that is not a valid Crockford symbol.
const invalid: u8 = 0xFF;

/// 256-entry decode table: symbol byte to 5-bit value, or `invalid`.
/// Lowercase-only and case-sensitive: it maps ONLY the lowercase
/// alphabet symbols and digits. Uppercase letters and the excluded
/// letters stay `invalid`, so they fail to decode. No case folding, no
/// `O`/`I`/`L` aliases.
const decode_table: [256]u8 = blk: {
    var table: [256]u8 = @splat(invalid);
    for (alphabet, 0..) |c, i| {
        table[c] = i;
    }
    break :blk table;
};

/// Symbols that encode `N` bytes: `8 * N / 5`, an integer because
/// `N` is a multiple of 5.
pub fn SymbolCount(comptime N: comptime_int) type {
    comptime {
        if (N == 0 or N % 5 != 0) {
            // 5 bits per symbol close only when the byte count is a
            // multiple of 5.
            @compileError("base32: byte count must be a positive multiple of 5");
        }
    }
    return [8 * N / 5]u8;
}

/// Decode exactly `8 * N / 5` lowercase Crockford-base32 symbols into
/// `N` bytes, MSB-first. Case-sensitive: errors on any symbol outside
/// the lowercase alphabet — uppercase and the excluded letters
/// `i`/`l`/`o`/`u` all fail. No padding: the bit counts close by
/// construction.
pub fn decode(comptime N: comptime_int, src: *const SymbolCount(N)) error{InvalidSymbol}![N]u8 {
    var out: [N]u8 = @splat(0);
    var acc: u16 = 0;
    var bits: u4 = 0;
    var out_index: usize = 0;
    for (src) |symbol| {
        const value = decode_table[symbol];
        if (value == invalid) return error.InvalidSymbol;
        assert(value < 32);
        // acc carries only the `bits` pending bits (masked each
        // iteration), so the shift stays well within u16 and never
        // overflows.
        acc = (acc << 5) | value;
        bits += 5;
        if (bits >= 8) {
            bits -= 8;
            out[out_index] = @truncate(acc >> bits);
            out_index += 1;
            acc &= (@as(u16, 1) << bits) - 1;
        }
    }
    // `8 * N` input bits packed into exactly `N` bytes, none left over.
    assert(out_index == out.len);
    assert(bits == 0);
    return out;
}

/// Encode `N` bytes into `8 * N / 5` lowercase Crockford-base32
/// symbols, MSB-first. The exact inverse of `decode`.
pub fn encode(comptime N: comptime_int, bytes: *const [N]u8) SymbolCount(N) {
    var out: SymbolCount(N) = @splat('0');
    var acc: u16 = 0;
    var bits: u4 = 0;
    var out_index: usize = 0;
    for (bytes) |byte| {
        acc = (acc << 8) | byte;
        bits += 8;
        while (bits >= 5) {
            bits -= 5;
            const value: u8 = @truncate((acc >> bits) & 0x1F);
            assert(value < 32);
            out[out_index] = alphabet[value];
            out_index += 1;
        }
        // Keep only the `bits` pending low bits so acc stays within u16.
        acc &= (@as(u16, 1) << bits) - 1;
    }
    // `8 * N` bits emitted as exactly `8 * N / 5` symbols, none left
    // over.
    assert(out_index == out.len);
    assert(bits == 0);
    return out;
}

test "round-trip: encode then decode is the identity" {
    const cases = [_][10]u8{
        @splat(0),
        @splat(0xFF),
        .{ 1, 2, 3, 4, 5, 6, 7, 8, 9, 10 },
        .{ 0xDE, 0xAD, 0xBE, 0xEF, 0x00, 0x11, 0x22, 0x33, 0x44, 0x55 },
    };
    for (cases) |tok| {
        const decoded = try decode(10, &encode(10, &tok));
        try testing.expectEqualSlices(u8, &tok, &decoded);
    }
}

test "known-answer vectors (hand-verified MSB-first packing)" {
    // All-zero bytes: sixteen '0'.
    try testing.expectEqualStrings("0000000000000000", &encode(10, &@splat(0)));
    // All-ones bytes: sixteen 'z' (each 5-bit group is 0b11111 == 31).
    try testing.expectEqualStrings("zzzzzzzzzzzzzzzz", &encode(10, &@splat(0xFF)));
    // Value 1 lives in the lowest 5 bits: last symbol '1'.
    const one: [10]u8 = .{ 0, 0, 0, 0, 0, 0, 0, 0, 0, 1 };
    try testing.expectEqualStrings("0000000000000001", &encode(10, &one));
    // Low byte 0x1F is the lowest 5 bits set: last symbol 'z'.
    const low31: [10]u8 = .{ 0, 0, 0, 0, 0, 0, 0, 0, 0, 0x1F };
    try testing.expectEqualStrings("000000000000000z", &encode(10, &low31));
    // Decode side of the vectors.
    try testing.expectEqual(@as([10]u8, @splat(0)), try decode(10, &"0000000000000000".*));
    try testing.expectEqual(@as([10]u8, @splat(0xFF)), try decode(10, &"zzzzzzzzzzzzzzzz".*));
}

test "every fixed shape round-trips, including the smallest" {
    // 5 bytes: 8 symbols — the smallest shape the bit counts close on.
    const small = [_]u8{ 0xAB, 0xCD, 0xEF, 0x01, 0x23 };
    const encoded = encode(5, &small);
    try testing.expectEqual(@as(usize, 8), encoded.len);
    try testing.expectEqualSlices(u8, &small, &(try decode(5, &encoded)));
    // 15 bytes: 24 symbols.
    const wide: [15]u8 = @splat(0x5A);
    const encoded_wide = encode(15, &wide);
    try testing.expectEqual(@as(usize, 24), encoded_wide.len);
    try testing.expectEqualSlices(u8, &wide, &(try decode(15, &encoded_wide)));
}

test "case-sensitive: uppercase and excluded letters are rejected" {
    // The wire contract is strictly lowercase. Uppercase input never
    // decodes, even for symbols that are valid in lowercase.
    try testing.expectError(error.InvalidSymbol, decode(10, &"ABCDEFGHJKMNPQRS".*));
    try testing.expectError(error.InvalidSymbol, decode(10, &"ABCDEFGHIJKLMNOP".*));
    try testing.expectError(error.InvalidSymbol, decode(10, &"ZZZZZZZZZZZZZZZZ".*));
    // No Crockford aliases: uppercase O/I/L do not fold to 0/1/1.
    try testing.expectError(error.InvalidSymbol, decode(10, &"OOOOOOOOOOOOOOIL".*));
    // The excluded letters are invalid in lowercase too.
    try testing.expectError(error.InvalidSymbol, decode(10, &"iiiiiiiiiiiiiiii".*));
    try testing.expectError(error.InvalidSymbol, decode(10, &"llllllllllllllll".*));
    try testing.expectError(error.InvalidSymbol, decode(10, &"oooooooooooooooo".*));
    try testing.expectError(error.InvalidSymbol, decode(10, &"uuuuuuuuuuuuuuuu".*));
    // Punctuation is not a symbol.
    try testing.expectError(error.InvalidSymbol, decode(10, &"!000000000000000".*));
}

test {
    testing.refAllDecls(@This());
}

/// Unpadded RFC 4648 section 6 base32 for arbitrary byte lengths.
///
/// The alphabet is the uppercase `A`-`Z`, `2`-`7` of
/// [RFC 4648 section 6](https://www.rfc-editor.org/rfc/rfc4648#section-6).
/// Padding is absent: `=` is not a symbol, and a trailing partial group
/// is written with the minimum number of symbols. A decode rejects a
/// length that cannot be a base32 encoding of whole bytes, a symbol
/// outside the alphabet, and nonzero unused bits in the final symbol.
/// Check digits and display groups belong to the caller.
pub const rfc4648 = struct {
    /// The base32 alphabet of RFC 4648 section 6, Table 3.
    const rfc_alphabet = "ABCDEFGHIJKLMNOPQRSTUVWXYZ234567";

    /// Errors returned by the RFC 4648 codec.
    pub const Error = error{
        /// A byte in the input is not an uppercase RFC 4648 base32 symbol.
        InvalidSymbol,
        /// The input length leaves a partial group that no whole byte count
        /// can produce. Valid lengths are `0`, `2`, `4`, `5`, `7` modulo 8.
        InvalidLength,
        /// The unused low bits of the final symbol are not zero.
        InvalidPadding,
        /// `dest` is too small for the encoded or decoded output.
        NoSpaceLeft,
    };

    /// Sentinel for a byte outside the RFC 4648 alphabet in the scalar table.
    const rfc_invalid: u8 = 0xFF;

    /// 256-entry scalar decode table: symbol byte to 5-bit value, or `invalid`.
    /// Uppercase only: lowercase, `0`, `1`, `8`, `9`, and `=` all stay invalid.
    const rfc_decode_table: [256]u8 = blk: {
        var table: [256]u8 = @splat(rfc_invalid);
        for (rfc_alphabet, 0..) |c, value| table[c] = @intCast(value);
        break :blk table;
    };

    /// The byte count `encode` writes for `source_len` input bytes.
    /// The RFC 4648 section 6 cases give `0, 2, 4, 5, 7` symbols for the
    /// final 0, 1, 2, 3, and 4 bytes.
    pub fn encodedLen(source_len: usize) usize {
        return (source_len * 8 + 4) / 5;
    }

    /// The largest byte count `decode` can produce for `source_len` input
    /// bytes. Use it to size a buffer in one pass, or `decodedLen` to size
    /// it exactly for a valid input.
    pub fn decodedUpperBound(source_len: usize) usize {
        return source_len / 8 * 5 + (source_len % 8) * 5 / 8;
    }

    /// The exact byte count `decode` writes for `source`, or the error
    /// `decode` returns for the length alone.
    pub fn decodedLen(source: []const u8) error{InvalidLength}!usize {
        const leftover = source.len % 8;
        if (leftover == 1 or leftover == 3 or leftover == 6) return error.InvalidLength;
        return source.len / 8 * 5 + leftover * 5 / 8;
    }

    /// Encode `source` into `dest` and return the symbols written.
    /// `dest.len` must be at least `encodedLen(source.len)`; a smaller
    /// buffer returns `error.NoSpaceLeft` without writing.
    pub fn encode(dest: []u8, source: []const u8) Error![]u8 {
        const out_len = encodedLen(source.len);
        if (dest.len < out_len) return error.NoSpaceLeft;

        var i: usize = 0;
        var o: usize = 0;
        if (comptime isa == .neon) {
            const done = neon.encodeBlocks(dest.ptr, source.ptr, source.len);
            i = done.source;
            o = done.dest;
        } else if (comptime isa == .avx2) {
            const done = x86.encodeBlocks(dest.ptr, source.ptr, source.len);
            i = done.source;
            o = done.dest;
        }
        while (i + 5 <= source.len) : (i += 5) {
            encodeGroup(dest[o..][0..8], source[i..][0..5]);
            o += 8;
        }
        const remaining = source.len - i;
        if (remaining != 0) {
            o += encodePartial(dest[o..], source[i..]);
        }
        assert(o == out_len);
        return dest[0..out_len];
    }

    /// Decode `source` into `dest` and return the bytes written.
    /// `dest.len` must be at least `decodedLen(source)`; a smaller buffer
    /// returns `error.NoSpaceLeft` before any symbol check.
    ///
    /// The input must be canonical: every symbol in the alphabet and the
    /// unused low bits of the final symbol zero.
    pub fn decode(dest: []u8, source: []const u8) Error![]u8 {
        const out_len = try decodedLen(source);
        if (dest.len < out_len) return error.NoSpaceLeft;

        var i: usize = 0;
        var o: usize = 0;
        if (comptime isa == .neon) {
            const consumed = try neon.decodeBlocks(dest.ptr, source.ptr, source.len);
            i = consumed;
            o = consumed / 16 * 10;
        } else if (comptime isa == .avx2) {
            const consumed = try x86.decodeBlocks(dest.ptr, source.ptr, source.len);
            i = consumed;
            o = consumed / 16 * 10;
        }
        while (i + 8 <= source.len) : (i += 8) {
            try decodeGroup(dest[o..][0..5], source[i..][0..8]);
            o += 5;
        }
        if (i < source.len) {
            o += try decodePartial(dest[o..], source[i..]);
        }
        assert(o == out_len);
        return dest[0..out_len];
    }

    /// Encode one whole 5-byte group into 8 symbols.
    inline fn encodeGroup(out: *[8]u8, bytes: *const [5]u8) void {
        const bits: u64 = @as(u64, bytes[0]) << 32 |
            @as(u64, bytes[1]) << 24 |
            @as(u64, bytes[2]) << 16 |
            @as(u64, bytes[3]) << 8 |
            bytes[4];
        inline for (0..8) |k| {
            const shift: u6 = 35 - 5 * k;
            out[k] = rfc_alphabet[@intCast((bits >> shift) & 31)];
        }
    }

    /// Encode the final 1..4 bytes into 2, 4, 5, or 7 symbols.
    fn encodePartial(dest: []u8, source: []const u8) usize {
        return switch (source.len) {
            1 => encodePartialN(1, dest, source),
            2 => encodePartialN(2, dest, source),
            3 => encodePartialN(3, dest, source),
            4 => encodePartialN(4, dest, source),
            else => unreachable,
        };
    }

    inline fn encodePartialN(comptime n: usize, dest: []u8, source: []const u8) usize {
        const bits = n * 8;
        const symbols = (bits + 4) / 5;
        const unset = symbols * 5 - bits;
        var accum: u64 = 0;
        inline for (0..n) |i| accum = (accum << 8) | source[i];
        const shifted = accum << unset;
        inline for (0..symbols) |k| {
            const shift = (symbols - 1 - k) * 5;
            dest[k] = rfc_alphabet[@intCast((shifted >> shift) & 31)];
        }
        return symbols;
    }

    /// Decode one whole 8-symbol group into 5 bytes.
    inline fn decodeGroup(out: *[5]u8, symbols: *const [8]u8) error{InvalidSymbol}!void {
        const q0 = rfc_decode_table[symbols[0]];
        const q1 = rfc_decode_table[symbols[1]];
        const q2 = rfc_decode_table[symbols[2]];
        const q3 = rfc_decode_table[symbols[3]];
        const q4 = rfc_decode_table[symbols[4]];
        const q5 = rfc_decode_table[symbols[5]];
        const q6 = rfc_decode_table[symbols[6]];
        const q7 = rfc_decode_table[symbols[7]];
        if (q0 | q1 | q2 | q3 | q4 | q5 | q6 | q7 >= 32) return error.InvalidSymbol;
        const bits: u64 = @as(u64, q0) << 35 |
            @as(u64, q1) << 30 |
            @as(u64, q2) << 25 |
            @as(u64, q3) << 20 |
            @as(u64, q4) << 15 |
            @as(u64, q5) << 10 |
            @as(u64, q6) << 5 |
            q7;
        out[0] = @truncate(bits >> 32);
        out[1] = @truncate(bits >> 24);
        out[2] = @truncate(bits >> 16);
        out[3] = @truncate(bits >> 8);
        out[4] = @truncate(bits);
    }

    /// Decode the final 2, 4, 5, or 7 symbols into 1, 2, 3, or 4 bytes.
    fn decodePartial(dest: []u8, symbols: []const u8) Error!usize {
        return switch (symbols.len) {
            2 => decodePartialN(2, dest, symbols),
            4 => decodePartialN(4, dest, symbols),
            5 => decodePartialN(5, dest, symbols),
            7 => decodePartialN(7, dest, symbols),
            else => unreachable,
        };
    }

    inline fn decodePartialN(comptime n: usize, dest: []u8, symbols: []const u8) Error!usize {
        const unused = (n * 5) % 8;
        const mask: u8 = (@as(u8, 1) << unused) - 1;
        var values: [n]u8 = undefined;
        var any: u8 = 0;
        inline for (0..n) |k| {
            values[k] = rfc_decode_table[symbols[k]];
            any |= values[k];
        }
        if (any >= 32) return error.InvalidSymbol;
        if (values[n - 1] & mask != 0) return error.InvalidPadding;
        var accum: u64 = 0;
        inline for (values) |value| accum = (accum << 5) | value;
        const data = accum >> unused;
        const bytes = n * 5 / 8;
        inline for (0..bytes) |k| {
            const shift = (bytes - 1 - k) * 8;
            dest[k] = @truncate(data >> shift);
        }
        return bytes;
    }

    /// Zig's self-hosted x86-64 backend rejects the vector register operands
    /// the AVX2 kernel uses, so only an LLVM build selects it.
    const llvm_backend = builtin.zig_backend == .stage2_llvm;

    const isa: Isa = blk: {
        if (builtin.cpu.arch == .aarch64) break :blk .neon;
        if (builtin.cpu.arch == .x86_64 and llvm_backend) {
            if (Target.x86.featureSetHas(builtin.cpu.features, .avx2)) break :blk .avx2;
        }
        break :blk .scalar;
    };

    const Isa = enum { scalar, neon, avx2 };

    /// Input and output offsets after the vector kernel consumes a prefix.
    const Progress = struct { source: usize, dest: usize };

    const Byte16 = @Vector(16, u8);
    const Byte32 = @Vector(32, u8);
    const Bytes16 = @Vector(16, u16);

    /// NEON kernels on aarch64: 10 bytes to 16 symbols, 16 symbols to 10
    /// bytes, with compile-time shuffles lowered to `tbl`.
    const neon = struct {
        /// Two 32-entry alphabet halves, indexed by [0..31].
        const enc_lo: Byte16 = rfc_alphabet[0..16].*;
        const enc_hi: Byte16 = rfc_alphabet[16..32].*;

        /// The big-endian 16-bit window each symbol's 5 bits live in, for
        /// one 5-byte group. The second group is the same mask five bytes on.
        const windows0_mask: @Vector(16, i32) = .{ 1, 0, 1, 0, 2, 1, 2, 1, 3, 2, 4, 3, 4, 3, 4, 3 };
        const windows1_mask: @Vector(16, i32) = .{ 6, 5, 6, 5, 7, 6, 7, 6, 8, 7, 9, 8, 9, 8, 9, 8 };
        /// Right shift that moves each symbol's 5-bit field to the low bits.
        const encode_shifts: @Vector(8, u4) = .{ 11, 6, 9, 4, 7, 10, 5, 0 };
        /// Low bytes of the 8 shifted u16 lanes from two groups, in order.
        const low_bytes_mask: @Vector(16, i32) = .{
            0,  2,  4,  6,  8,  10,  12,  14,
            -1, -3, -5, -7, -9, -11, -13, -15,
        };

        /// 48-entry decode table indexed by `c - '2'`: each valid symbol maps
        /// to its 5-bit value, and every other index is `0xFF`. The value
        /// needs no mask before packing, and a byte-wise OR accumulator with
        /// a bit beyond bit 4 set rejects a block.
        const decode_lut: [48]u8 = blk: {
            var out: [48]u8 = @splat(0xFF);
            for (rfc_alphabet, 0..) |c, value| {
                out[c - '2'] = @intCast(value);
            }
            break :blk out;
        };
        const decode_lut0: Byte16 = decode_lut[0..16].*;
        const decode_lut1: Byte16 = decode_lut[16..32].*;
        const decode_lut2: Byte16 = decode_lut[32..48].*;

        /// Left shift that places each 5-bit value in its output window.
        const decode_shifts: @Vector(8, u4) = .{ 11, 6, 9, 4, 7, 10, 5, 8 };

        /// Byte gathers that OR the shifted windows into 10 output bytes.
        const gather0_mask: @Vector(16, i32) = .{
            1, 2, 6, 8, 12, -2, -3, -7, -9, -13, 0, 0, 0, 0, 0, 0,
        };
        const gather1_mask: @Vector(16, i32) = .{
            3, 5, 9, 11, 15, -4, -6, -10, -12, -16, 0, 0, 0, 0, 0, 0,
        };
        const gather2_mask: @Vector(16, i32) = .{
            0, 7, 0, 13, 0, 0, -8, 0, -14, 0, 0, 0, 0, 0, 0, 0,
        };
        /// Encode one pair of 5-byte groups: 10 bytes in, 16 symbols out.
        inline fn encodeTen(dest: [*]u8, o: usize, input: Byte16) void {
            const shifts = encode_shifts;
            const low_mask = low_bytes_mask;
            const w0: Byte16 = @shuffle(u8, input, undefined, windows0_mask);
            const w1: Byte16 = @shuffle(u8, input, undefined, windows1_mask);
            const f0: @Vector(8, u16) = @as(@Vector(8, u16), @bitCast(w0)) >> shifts;
            const f1: @Vector(8, u16) = @as(@Vector(8, u16), @bitCast(w1)) >> shifts;
            const indices = @shuffle(
                u8,
                @as(Byte16, @bitCast(f0)),
                @as(Byte16, @bitCast(f1)),
                low_mask,
            ) & @as(Byte16, @splat(0x1F));
            dest[o..][0..16].* = lookup32(enc_lo, enc_hi, indices);
        }

        /// Encode whole pairs of 5-byte groups: 10 bytes in, 16 symbols out.
        /// Every complete 16-byte load runs here; a final 10-byte pair that
        /// cannot read 16 bytes safely is loaded as two narrow reads. The
        /// scalar tail owns the last 1..9 bytes.
        fn encodeBlocks(dest: [*]u8, source: [*]const u8, len: usize) Progress {
            var i: usize = 0;
            var o: usize = 0;
            while (i + 16 <= len) : ({
                i += 10;
                o += 16;
            }) {
                encodeTen(dest, o, source[i..][0..16].*);
            }
            if (i + 10 <= len) {
                const lo: u64 = mem.readInt(u64, source[i..][0..8], .little);
                const hi: u16 = mem.readInt(u16, source[i + 8 ..][0..2], .little);
                const input: Byte16 = @bitCast(@Vector(2, u64){ lo, @as(u64, hi) });
                encodeTen(dest, o, input);
                i += 10;
                o += 16;
            }
            return .{ .source = i, .dest = o };
        }

        /// Map 16 symbols to their 5-bit values, or `0xFF` for a byte outside
        /// the alphabet. A block is valid iff every ORed byte stays below 32.
        inline fn mapBlock(chars: Byte16) Byte16 {
            return lookup48(
                decode_lut0,
                decode_lut1,
                decode_lut2,
                chars -% @as(Byte16, @splat('2')),
            );
        }

        /// Pack 16 validated 5-bit values into 10 output bytes.
        inline fn packBlock(mapped: Byte16) Byte16 {
            const shifts = decode_shifts;
            const g0 = gather0_mask;
            const g1 = gather1_mask;
            const g2 = gather2_mask;
            const low: @Vector(8, u8) = @shuffle(
                u8,
                mapped,
                undefined,
                @Vector(8, i32){ 0, 1, 2, 3, 4, 5, 6, 7 },
            );
            const high: @Vector(8, u8) = @shuffle(
                u8,
                mapped,
                undefined,
                @Vector(8, i32){ 8, 9, 10, 11, 12, 13, 14, 15 },
            );
            const wide0: @Vector(8, u16) = @intCast(low);
            const wide1: @Vector(8, u16) = @intCast(high);
            const shifted0 = wide0 << shifts;
            const shifted1 = wide1 << shifts;
            const bytes0: Byte16 = @bitCast(shifted0);
            const bytes1: Byte16 = @bitCast(shifted1);
            // The unused positions of g2 select byte 0 of bytes0, which is
            // always zero: the low byte of q0 << 11 holds no data.
            return @shuffle(u8, bytes0, bytes1, g0) |
                @shuffle(u8, bytes0, bytes1, g1) |
                @shuffle(u8, bytes0, bytes1, g2);
        }

        /// Decode whole 16-symbol blocks: 16 symbols in, 10 bytes out. The
        /// validity of every block folds into one byte-wise OR and is tested
        /// once at the end. An invalid symbol returns `error.InvalidSymbol`
        /// after the loop; the output bytes written before the error are
        /// unspecified.
        ///
        /// Every block but the last writes 16 bytes so the next block
        /// overwrites the 6-byte overrun; the last writes 8 + 2.
        fn decodeBlocks(
            dest: [*]u8,
            source: [*]const u8,
            len: usize,
        ) error{InvalidSymbol}!usize {
            const blocks = len / 16;
            if (blocks == 0) return 0;
            var bad: Byte16 = @splat(0);
            var k: usize = 0;
            while (k + 1 < blocks) : (k += 1) {
                const mapped = mapBlock(source[k * 16 ..][0..16].*);
                bad |= mapped;
                dest[k * 10 ..][0..16].* = packBlock(mapped);
            }
            const last = blocks - 1;
            const mapped = mapBlock(source[last * 16 ..][0..16].*);
            bad |= mapped;
            const block = packBlock(mapped);
            const bytes: [16]u8 = block;
            dest[last * 10 ..][0..8].* = bytes[0..8].*;
            dest[last * 10 + 8 ..][0..2].* = bytes[8..10].*;
            if (@reduce(.Max, bad) > 31) return error.InvalidSymbol;
            return blocks * 16;
        }

        /// 32-entry alphabet lookup through two NEON table registers.
        inline fn lookup32(lo: Byte16, hi: Byte16, index: Byte16) Byte16 {
            var out: Byte16 = undefined;
            asm volatile ("tbl %[out].16b, {%[lo].16b, %[hi].16b}, %[index].16b"
                : [out] "=w" (out),
                : [lo] "{v20}" (lo),
                  [hi] "{v21}" (hi),
                  [index] "w" (index),
            );
            return out;
        }

        /// 48-entry symbol lookup through three NEON table registers.
        inline fn lookup48(t0: Byte16, t1: Byte16, t2: Byte16, index: Byte16) Byte16 {
            var out: Byte16 = undefined;
            asm volatile ("tbl %[out].16b, {%[t0].16b, %[t1].16b, %[t2].16b}, %[index].16b"
                : [out] "=w" (out),
                : [t0] "{v24}" (t0),
                  [t1] "{v25}" (t1),
                  [t2] "{v26}" (t2),
                  [index] "w" (index),
            );
            return out;
        }
    };

    /// AVX2 kernels, selected on x86-64 builds whose target CPU has AVX2.
    /// Encode takes whole 10-byte pairs (16 symbols); decode takes whole
    /// 16-symbol blocks (10 bytes), the same shapes as the NEON kernels.
    const x86 = struct {
        /// One 5-byte group's windows follow the little-endian layout
        /// `pmulhuw` shifts: 16-bit windows in bytes [0..15].
        const encode_windows_mask: @Vector(32, i32) = .{
            0,  0,  1,  0,  1,  1,  2,  1,  3,  2,  3,  3,  4,  3,  4,  4,
            16, 16, 17, 16, 17, 17, 18, 17, 19, 18, 19, 19, 20, 19, 20, 20,
        };
        /// Per-lane powers of two whose high 16-bit product shifts each
        /// window down to its 5-bit field.
        const encode_mul: Bytes16 = .{
            32, 1024, 128, 4096, 512, 64, 2048, 256,
            32, 1024, 128, 4096, 512, 64, 2048, 256,
        };
        const encode_pack_mask: @Vector(32, i32) = .{
            0,  2,  4,  6,  8,  10, 12, 14, -1, -1, -1, -1, -1, -1, -1, -1,
            16, 18, 20, 22, 24, 26, 28, 30, -1, -1, -1, -1, -1, -1, -1, -1,
        };
        const encode_join_mask: @Vector(32, i32) = .{
            0,  1,  2,  3,  4,  5,  6,  7,  8,  9,   10,  11,  12,  13,  14,  15,
            -1, -2, -3, -4, -5, -6, -7, -8, -9, -10, -11, -12, -13, -14, -15, -16,
        };
        const encode_out_mask: @Vector(16, i32) = .{
            0, 1, 2, 3, 4, 5, 6, 7, 16, 17, 18, 19, 20, 21, 22, 23,
        };

        /// Packing the 16 values of two 8-char groups into the same 16-bit
        /// lane layout as NEON uses one `vpmullw`, then three `vpshufb`
        /// gathers.
        const decode_shift_mul: Bytes16 = .{
            2048, 64, 512, 16, 128, 1024, 32, 256,
            2048, 64, 512, 16, 128, 1024, 32, 256,
        };
        const gather0_mask: @Vector(32, i32) = .{
            1,  2,  6,  8,  12, -1, -1, -1, -1, -1, -1, -1, -1, -1, -1, -1,
            17, 18, 22, 24, 28, -1, -1, -1, -1, -1, -1, -1, -1, -1, -1, -1,
        };
        const gather1_mask: @Vector(32, i32) = .{
            3,  5,  9,  11, 15, -1, -1, -1, -1, -1, -1, -1, -1, -1, -1, -1,
            19, 21, 25, 27, 31, -1, -1, -1, -1, -1, -1, -1, -1, -1, -1, -1,
        };
        const gather2_mask: @Vector(32, i32) = .{
            -1, 7,  -1, 13, -1, -1, -1, -1, -1, -1, -1, -1, -1, -1, -1, -1,
            -1, 23, -1, 29, -1, -1, -1, -1, -1, -1, -1, -1, -1, -1, -1, -1,
        };
        const zeros: Byte32 = @splat(0);

        inline fn join(a: Byte16, b: Byte16) Byte32 {
            return @shuffle(u8, a, b, encode_join_mask);
        }

        /// One 10-byte pair in the two 128-bit lanes to 16 symbols.
        inline fn encodeTen(input: Byte32) Byte16 {
            const windows: Byte32 = @shuffle(u8, input, undefined, encode_windows_mask);
            const fields = mulhiU16(
                @as(Bytes16, @bitCast(windows)),
                encode_mul,
            );
            const masked = @as(Byte32, @bitCast(fields)) & @as(Byte32, @splat(0x1F));
            const values = @shuffle(u8, masked, zeros, encode_pack_mask);
            const signed: @Vector(32, i8) = @bitCast(values);
            const above_25 = signed > @as(@Vector(32, i8), @splat(25));
            const adjust = @select(u8, above_25, @as(Byte32, @splat(41)), zeros);
            const chars = values +% @as(Byte32, @splat(65)) -% adjust;
            return @shuffle(u8, chars, undefined, encode_out_mask);
        }

        fn encodeBlocks(dest: [*]u8, source: [*]const u8, len: usize) Progress {
            var i: usize = 0;
            var o: usize = 0;
            while (i + 21 <= len) : ({
                i += 10;
                o += 16;
            }) {
                const a: Byte16 = source[i..][0..16].*;
                const b: Byte16 = source[i + 5 ..][0..16].*;
                dest[o..][0..16].* = encodeTen(join(a, b));
            }
            if (i + 10 <= len) {
                const first: u64 = @as(u32, mem.readInt(u32, source[i..][0..4], .little)) |
                    (@as(u64, source[i + 4]) << 32);
                const second: u64 = @as(u32, mem.readInt(u32, source[i + 5 ..][0..4], .little)) |
                    (@as(u64, source[i + 9]) << 32);
                const input: Byte32 = @bitCast(@Vector(4, u64){ first, 0, second, 0 });
                dest[o..][0..16].* = encodeTen(input);
                i += 10;
                o += 16;
            }
            return .{ .source = i, .dest = o };
        }

        inline fn mulhiU16(a: Bytes16, b: Bytes16) Bytes16 {
            var out: Bytes16 = undefined;
            asm volatile ("vpmulhuw %[b], %[a], %[o]"
                : [o] "=v" (out),
                : [a] "v" (a),
                  [b] "v" (b),
            );
            return out;
        }

        inline fn mapBlock(chars: Byte16) Byte16 {
            const upper = chars -% @as(Byte16, @splat('A'));
            const digit = chars -% @as(Byte16, @splat('2'));
            const up_ok = upper <= @as(Byte16, @splat(25));
            const dg_ok = digit <= @as(Byte16, @splat(5));
            return @select(
                u8,
                up_ok,
                upper,
                @select(
                    u8,
                    dg_ok,
                    digit +% @as(Byte16, @splat(26)),
                    @as(Byte16, @splat(0xFF)),
                ),
            );
        }

        inline fn packBlock(mapped: Byte16) Byte32 {
            const wide: Bytes16 = @intCast(mapped);
            const shifted = wide *% decode_shift_mul;
            const bytes: Byte32 = @bitCast(shifted);
            return @shuffle(u8, bytes, zeros, gather0_mask) |
                @shuffle(u8, bytes, zeros, gather1_mask) |
                @shuffle(u8, bytes, zeros, gather2_mask);
        }

        inline fn store10(dest: [*]u8, o: usize, lanes: Byte32) void {
            const bytes: [32]u8 = lanes;
            dest[o..][0..4].* = bytes[0..4].*;
            dest[o + 4] = bytes[4];
            dest[o + 5 ..][0..4].* = bytes[16..20].*;
            dest[o + 9] = bytes[20];
        }

        /// Decode whole 16-symbol blocks through two 8-symbol lanes. Each
        /// block writes exactly 10 bytes, so the last block needs no special
        /// store path.
        fn decodeBlocks(
            dest: [*]u8,
            source: [*]const u8,
            len: usize,
        ) error{InvalidSymbol}!usize {
            const blocks = len / 16;
            if (blocks == 0) return 0;
            var bad: Byte16 = @splat(0);
            var k: usize = 0;
            while (k + 1 < blocks) : (k += 1) {
                const chars: Byte16 = source[k * 16 ..][0..16].*;
                const mapped = mapBlock(chars);
                bad |= mapped;
                store10(dest, k * 10, packBlock(mapped));
            }
            const last = blocks - 1;
            const chars: Byte16 = source[last * 16 ..][0..16].*;
            const mapped = mapBlock(chars);
            bad |= mapped;
            store10(dest, last * 10, packBlock(mapped));
            if (@reduce(.Max, bad) > 31) return error.InvalidSymbol;
            return blocks * 16;
        }
    };
};

test "rfc4648: RFC 4648 section 10 vectors without padding" {
    // RFC 4648 section 10 BASE32 vectors with the '=' padding removed. The
    // section 10 vectors are the independent oracle for the alphabet and
    // partial-group bit placement.
    const vectors = [_]struct { plain: []const u8, encoded: []const u8 }{
        .{ .plain = "", .encoded = "" },
        .{ .plain = "f", .encoded = "MY" },
        .{ .plain = "fo", .encoded = "MZXQ" },
        .{ .plain = "foo", .encoded = "MZXW6" },
        .{ .plain = "foob", .encoded = "MZXW6YQ" },
        .{ .plain = "fooba", .encoded = "MZXW6YTB" },
        .{ .plain = "foobar", .encoded = "MZXW6YTBOI" },
    };
    var encoded_buf: [64]u8 = undefined;
    var decoded_buf: [64]u8 = undefined;
    for (vectors) |case| {
        try testing.expectEqual(rfc4648.encodedLen(case.plain.len), case.encoded.len);
        try testing.expectEqualStrings(
            case.encoded,
            try rfc4648.encode(&encoded_buf, case.plain),
        );
        const decoded = try rfc4648.decode(&decoded_buf, case.encoded);
        try testing.expectEqualSlices(u8, case.plain, decoded);
        try testing.expectEqual(case.plain.len, try rfc4648.decodedLen(case.encoded));
        try testing.expect(rfc4648.decodedUpperBound(case.encoded.len) >= case.plain.len);
    }
}

test "rfc4648: a 32-byte digest matches python base64.b32encode" {
    // The 52-symbol string for bytes 0..31 was produced independently with
    // python3 -c 'import base64; print(base64.b32encode(bytes(range(32))).decode().rstrip("="))'.
    var digest: [32]u8 = undefined;
    for (&digest, 0..) |*byte, i| byte.* = @intCast(i);
    const expected = "AAAQEAYEAUDAOCAJBIFQYDIOB4IBCEQTCQKRMFYYDENBWHA5DYPQ";
    var encoded_buf: [rfc4648.encodedLen(32)]u8 = undefined;
    const encoded = try rfc4648.encode(&encoded_buf, &digest);
    try testing.expectEqualStrings(expected, encoded);
    try testing.expectEqual(@as(usize, 52), encoded.len);
    var decoded_buf: [32]u8 = undefined;
    const decoded = try rfc4648.decode(&decoded_buf, encoded);
    try testing.expectEqualSlices(u8, &digest, decoded);
}

test "rfc4648: every byte length round-trips" {
    // Exact-sized destination slices exercise the vector tail stores and the
    // scalar partial paths together.
    var source: [256]u8 = undefined;
    for (&source, 0..) |*byte, i| byte.* = @truncate(i *% 197 +% 31);
    var encoded_buf: [rfc4648.encodedLen(256)]u8 = undefined;
    var decoded_buf: [256]u8 = undefined;
    for (0..source.len + 1) |len| {
        const need = rfc4648.encodedLen(len);
        const encoded = try rfc4648.encode(encoded_buf[0..need], source[0..len]);
        try testing.expectEqual(need, encoded.len);
        const decoded = try rfc4648.decode(decoded_buf[0..len], encoded);
        try testing.expectEqualSlices(u8, source[0..len], decoded);
        try testing.expectEqual(len, try rfc4648.decodedLen(encoded));
    }
}

test "rfc4648: reject invalid symbols in vector blocks and the tail" {
    const valid = "AAAQEAYEAUDAOCAJBIFQYDIOB4IBCEQTCQKRMFYYDENBWHA5DYPQ";
    var text: [52]u8 = valid.*;
    var out: [32]u8 = undefined;
    // A bad symbol in the first, middle, and last vector blocks, then the tail.
    for ([_]usize{ 0, 20, 40, 48 }) |index| {
        text = valid.*;
        text[index] = if (index % 2 == 0) 'a' else '=';
        try testing.expectError(error.InvalidSymbol, rfc4648.decode(&out, &text));
    }
}

test "rfc4648: empty input" {
    var empty: [0]u8 = .{};
    try testing.expectEqualStrings("", try rfc4648.encode(&empty, ""));
    try testing.expectEqualSlices(u8, "", try rfc4648.decode(&empty, ""));
    try testing.expectEqual(@as(usize, 0), rfc4648.encodedLen(0));
    try testing.expectEqual(@as(usize, 0), try rfc4648.decodedLen(""));
}

test "rfc4648: reject invalid symbols" {
    // Lowercase, digits outside 2..7, '=', and non-symbol bytes are rejected.
    const cases = [_][]const u8{
        "my",
        "MZ!Q",
        "MZXW6===",
        "00000000",
        "11111111",
        "88888888",
        "99999999",
        "MZXW6YT\n",
        "mZXW6YTB",
    };
    var out: [8]u8 = undefined;
    for (cases) |case| {
        try testing.expectError(error.InvalidSymbol, rfc4648.decode(&out, case));
    }
    // The excluded Crockford letters are ordinary RFC 4648 symbols.
    try testing.expectEqual(@as(usize, 2), (try rfc4648.decode(&out, "IIIA")).len);
}

test "rfc4648: reject impossible lengths" {
    var out: [64]u8 = undefined;
    for ([_]usize{ 1, 3, 6, 9, 11, 14, 17, 19, 22 }) |len| {
        var text: [32]u8 = @splat('A');
        try testing.expectError(error.InvalidLength, rfc4648.decodedLen(text[0..len]));
        try testing.expectError(error.InvalidLength, rfc4648.decode(&out, text[0..len]));
    }
}

test "rfc4648: reject nonzero unused bits in the final symbol" {
    // Each partial group has 2, 4, 1, or 3 unused low bits in its final
    // symbol, and those bits must be zero (RFC 4648 section 6's special
    // processing pads with zero bits).
    var out: [16]u8 = undefined;
    // 2 symbols -> 1 byte, last symbol must have low 2 bits zero.
    try testing.expectError(error.InvalidPadding, rfc4648.decode(&out, "MZ"));
    // 4 symbols -> 2 bytes, last symbol must have low 4 bits zero.
    try testing.expectError(error.InvalidPadding, rfc4648.decode(&out, "MZXR"));
    // 5 symbols -> 3 bytes, last symbol must have low 1 bit zero.
    try testing.expectError(error.InvalidPadding, rfc4648.decode(&out, "MZXW7"));
    // 7 symbols -> 4 bytes, last symbol must have low 3 bits zero.
    try testing.expectError(error.InvalidPadding, rfc4648.decode(&out, "MZXW6YR"));
}

test "rfc4648: output buffers that are too small" {
    var small: [4]u8 = @splat(0xA5);
    const kept = small;
    try testing.expectError(error.NoSpaceLeft, rfc4648.encode(&small, "foobar"));
    try testing.expectError(error.NoSpaceLeft, rfc4648.encode(&small, "1234"));
    try testing.expectEqualSlices(u8, &kept, &small);
    var zero: [0]u8 = .{};
    try testing.expectError(error.NoSpaceLeft, rfc4648.encode(&zero, "f"));
    var exact: [rfc4648.encodedLen(6)]u8 = undefined;
    try testing.expectEqualStrings("MZXW6YTBOI", try rfc4648.encode(&exact, "foobar"));
}

test "rfc4648: decode destination too small" {
    var small: [1]u8 = @splat(0xA5);
    const kept = small;
    try testing.expectError(error.NoSpaceLeft, rfc4648.decode(&small, "MZXW6YTBOI"));
    try testing.expectEqualSlices(u8, &kept, &small);
    var zero: [0]u8 = .{};
    try testing.expectError(error.NoSpaceLeft, rfc4648.decode(&zero, "MY"));
}
