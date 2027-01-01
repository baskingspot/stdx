// XXH3-128 ported from Cyan4973/xxHash xxhash.h (repository root), tag v0.8.4.
// The algorithm and constants are transcribed verbatim; the structure is
// adapted to Zig (readInt reads, u128 multiply, AArch64 LLVM 6:2
// NEON long path, x86 LLVM AVX2 and AVX-512F long paths, scalar fallback
// elsewhere).
//
// xxHash - Extremely Fast Hash algorithm
// Header File
// Copyright (C) 2012-2023 Yann Collet
//
// BSD 2-Clause License (https://www.opensource.org/licenses/bsd-license.php)
//
// Redistribution and use in source and binary forms, with or without
// modification, are permitted provided that the following conditions are
// met:
//
//    * Redistributions of source code must retain the above copyright
//      notice, this list of conditions and the following disclaimer.
//    * Redistributions in binary form must reproduce the above
//      copyright notice, this list of conditions and the following disclaimer
//      in the documentation and/or other materials provided with the
//      distribution.
//
// THIS SOFTWARE IS PROVIDED BY THE COPYRIGHT HOLDERS AND CONTRIBUTORS
// "AS IS" AND ANY EXPRESS OR IMPLIED WARRANTIES, INCLUDING, BUT NOT
// LIMITED TO, THE IMPLIED WARRANTIES OF MERCHANTABILITY AND FITNESS FOR
// A PARTICULAR PURPOSE ARE DISCLAIMED. IN NO EVENT SHALL THE COPYRIGHT
// OWNER OR CONTRIBUTORS BE LIABLE FOR ANY DIRECT, INDIRECT, INCIDENTAL,
// SPECIAL, EXEMPLARY, OR CONSEQUENTIAL DAMAGES (INCLUDING, BUT NOT
// LIMITED TO, PROCUREMENT OF SUBSTITUTE GOODS OR SERVICES; LOSS OF USE,
// DATA, OR PROFITS; OR BUSINESS INTERRUPTION) HOWEVER CAUSED AND ON ANY
// THEORY OF LIABILITY, WHETHER IN CONTRACT, STRICT LIABILITY, OR TORT
// (INCLUDING NEGLIGENCE OR OTHERWISE) ARISING IN ANY WAY OUT OF THE USE
// OF THIS SOFTWARE, EVEN IF ADVISED OF THE POSSIBILITY OF SUCH DAMAGE.

//! XXH3-128: the 128-bit member of xxHash's XXH3 family, for file checksums
//! and stored digests that must match the reference implementation.
//!
//! `hash(seed, input)` is one-shot and returns the low 64 bits in the low
//! half and the high 64 bits in the high half, matching `XXH128_hash_t`'s
//! `low64` and `high64` fields. Every read is unaligned little-endian, so
//! the result is independent of the host. Pass seed 0 for upstream's
//! unseeded `XXH3_128bits`; any other seed matches
//! `XXH3_128bits_withSeed`. It is non-cryptographic: use it for corruption
//! checks, not authentication.

const std = @import("std");
const math = std.math;
const mem = std.mem;
const testing = std.testing;
const builtin = @import("builtin");

const prime32_1: u64 = 0x9E37_79B1;
const prime32_2: u64 = 0x85EB_CA77;
const prime32_3: u64 = 0xC2B2_AE3D;
const prime64_1: u64 = 0x9E37_79B1_85EB_CA87;
const prime64_2: u64 = 0xC2B2_AE3D_27D4_EB4F;
const prime64_3: u64 = 0x1656_67B1_9E37_79F9;
const prime64_4: u64 = 0x85EB_CA77_C2B2_AE63;
const prime64_5: u64 = 0x27D4_EB2F_1656_67C5;
const prime_mx1: u64 = 0x1656_6791_9E37_79F9;
const prime_mx2: u64 = 0x9FB2_1C65_1E98_DF25;

/// The 64-byte stripe width and the eight accumulator lanes per stripe.
const stripe_len = 64;
const acc_count = 8;

/// The default secret from FARSH, upstream's `XXH3_kSecret`. Its full 192
/// bytes include the tail read by the last stripe and the merge.
const secret_size = 192;
const secret_min = 136;
const secret_consume_rate = 8;
const secret_lastacc_start = 7;
const secret_mergeaccs_start = 11;
const midsize_max = 240;
const midsize_start_offset = 3;
const midsize_last_offset = 17;

// LLVM selects the vector paths at compile time. Other backends use scalar code.
const use_aarch64_vector = builtin.cpu.arch == .aarch64 and
    std.Target.aarch64.featureSetHas(builtin.cpu.features, .neon) and
    builtin.zig_backend == .stage2_llvm;
const apple_vector = use_aarch64_vector and builtin.os.tag.isDarwin();

// On Apple, a vector secret load that straddles a 16 KiB page boundary is
// about twice as slow. Align the default secret so it stays in one page.
const secret_align = if (apple_vector) 16 * 1024 else 1;
const default_secret: [secret_size]u8 align(secret_align) = .{
    0xb8, 0xfe, 0x6c, 0x39, 0x23, 0xa4, 0x4b, 0xbe, 0x7c, 0x01, 0x81, 0x2c, 0xf7, 0x21, 0xad, 0x1c,
    0xde, 0xd4, 0x6d, 0xe9, 0x83, 0x90, 0x97, 0xdb, 0x72, 0x40, 0xa4, 0xa4, 0xb7, 0xb3, 0x67, 0x1f,
    0xcb, 0x79, 0xe6, 0x4e, 0xcc, 0xc0, 0xe5, 0x78, 0x82, 0x5a, 0xd0, 0x7d, 0xcc, 0xff, 0x72, 0x21,
    0xb8, 0x08, 0x46, 0x74, 0xf7, 0x43, 0x24, 0x8e, 0xe0, 0x35, 0x90, 0xe6, 0x81, 0x3a, 0x26, 0x4c,
    0x3c, 0x28, 0x52, 0xbb, 0x91, 0xc3, 0x00, 0xcb, 0x88, 0xd0, 0x65, 0x8b, 0x1b, 0x53, 0x2e, 0xa3,
    0x71, 0x64, 0x48, 0x97, 0xa2, 0x0d, 0xf9, 0x4e, 0x38, 0x19, 0xef, 0x46, 0xa9, 0xde, 0xac, 0xd8,
    0xa8, 0xfa, 0x76, 0x3f, 0xe3, 0x9c, 0x34, 0x3f, 0xf9, 0xdc, 0xbb, 0xc7, 0xc7, 0x0b, 0x4f, 0x1d,
    0x8a, 0x51, 0xe0, 0x4b, 0xcd, 0xb4, 0x59, 0x31, 0xc8, 0x9f, 0x7e, 0xc9, 0xd9, 0x78, 0x73, 0x64,
    0xea, 0xc5, 0xac, 0x83, 0x34, 0xd3, 0xeb, 0xc3, 0xc5, 0x81, 0xa0, 0xff, 0xfa, 0x13, 0x63, 0xeb,
    0x17, 0x0d, 0xdd, 0x51, 0xb7, 0xf0, 0xda, 0x49, 0xd3, 0x16, 0x55, 0x26, 0x29, 0xd4, 0x68, 0x9e,
    0x2b, 0x16, 0xbe, 0x58, 0x7d, 0x47, 0xa1, 0xfc, 0x8f, 0xf8, 0xb8, 0xd1, 0x7a, 0xd0, 0x31, 0xce,
    0x45, 0xcb, 0x3a, 0x8f, 0x95, 0x16, 0x04, 0x28, 0xaf, 0xd7, 0xfb, 0xca, 0xbb, 0x4b, 0x40, 0x7e,
};

/// The initial state of the long-input accumulators: upstream's fixed
/// schedule of primes, in lane order.
const init_acc: [acc_count]u64 = .{
    prime32_3, prime64_1, prime64_2, prime64_3,
    prime64_4, prime32_2, prime64_5, prime32_1,
};

/// The two halves of an XXH3-128 digest.
const Hash128 = struct {
    low: u64,
    high: u64,
};

inline fn read32(p: [*]const u8, offset: usize) u32 {
    return mem.readInt(u32, p[offset..][0..4], .little);
}

inline fn read64(p: [*]const u8, offset: usize) u64 {
    return mem.readInt(u64, p[offset..][0..8], .little);
}

inline fn write64(p: [*]u8, offset: usize, value: u64) void {
    mem.writeInt(u64, p[offset..][0..8], value, .little);
}

/// A 64x64 -> 128 widening multiply, as `XXH_mult64to128` returns it.
inline fn multiply128(a: u64, b: u64) Hash128 {
    const product: u128 = @as(u128, a) * @as(u128, b);
    return .{
        .low = @truncate(product),
        .high = @truncate(product >> 64),
    };
}

/// Upstream's `XXH3_mul128_fold64`: multiply, then XOR the halves.
inline fn mul128Fold64(a: u64, b: u64) u64 {
    const product: u128 = @as(u128, a) * @as(u128, b);
    return @as(u64, @truncate(product)) ^ @as(u64, @truncate(product >> 64));
}

/// Upstream's `XXH3_avalanche`, the short finalizer for mixed input.
inline fn avalanche(value: u64) u64 {
    var h = value;
    h ^= h >> 37;
    h *%= prime_mx1;
    h ^= h >> 32;
    return h;
}

/// Upstream's `XXH64_avalanche`, the stronger finalizer for short input.
inline fn xxh64Avalanche(value: u64) u64 {
    var h = value;
    h ^= h >> 33;
    h *%= prime64_2;
    h ^= h >> 29;
    h *%= prime64_3;
    h ^= h >> 32;
    return h;
}

/// XXH3-128 of `input` with `seed`: low64 in the low 64 bits, high64 in the
/// high 64 bits.
///
/// Seed 0 is upstream's `XXH3_128bits`; every other seed is
/// `XXH3_128bits_withSeed`. The seed is mixed into every route, including
/// the long-input secret schedule.
pub fn hash(seed: u64, input: []const u8) u128 {
    const result = hashInternal(seed, input);
    return (@as(u128, result.high) << 64) | result.low;
}

fn hashInternal(seed: u64, input: []const u8) Hash128 {
    const len = input.len;
    if (len <= 16) return hash0to16(seed, input);
    if (len <= 128) return hash17to128(seed, input);
    if (len <= midsize_max) return hash129to240(seed, input);
    return hashLong(seed, input);
}

/// Lengths 0 through 16. Each route reads the whole input at once; the
/// length picks the secret schedule and the finalizer.
fn hash0to16(seed: u64, input: []const u8) Hash128 {
    const len = input.len;
    if (len > 8) return hash9to16(seed, input);
    if (len >= 4) return hash4to8(seed, input);
    if (len != 0) return hash1to3(seed, input);

    const secret: [*]const u8 = &default_secret;
    const bitflip_low = read64(secret, 64) ^ read64(secret, 72);
    const bitflip_high = read64(secret, 80) ^ read64(secret, 88);
    return .{
        .low = xxh64Avalanche(seed ^ bitflip_low),
        .high = xxh64Avalanche(seed ^ bitflip_high),
    };
}

fn hash1to3(seed: u64, input: []const u8) Hash128 {
    const len = input.len;
    const c1 = input[0];
    const c2 = input[len >> 1];
    const c3 = input[len - 1];
    const combined_low: u32 = (@as(u32, c1) << 16) |
        (@as(u32, c2) << 24) |
        @as(u32, c3) |
        (@as(u32, @intCast(len)) << 8);
    const combined_high = math.rotl(u32, @byteSwap(combined_low), 13);

    const secret: [*]const u8 = &default_secret;
    const bitflip_low = @as(u64, read32(secret, 0) ^ read32(secret, 4)) +% seed;
    const bitflip_high = @as(u64, read32(secret, 8) ^ read32(secret, 12)) -% seed;
    return .{
        .low = xxh64Avalanche(@as(u64, combined_low) ^ bitflip_low),
        .high = xxh64Avalanche(@as(u64, combined_high) ^ bitflip_high),
    };
}

fn hash4to8(seed_in: u64, input: []const u8) Hash128 {
    const len = input.len;
    const seed_low: u32 = @truncate(seed_in);
    const seed = seed_in ^ (@as(u64, @byteSwap(seed_low)) << 32);

    const input_low = read32(input.ptr, 0);
    const input_high = read32(input.ptr, len - 4);
    const input_64 = @as(u64, input_low) + (@as(u64, input_high) << 32);
    const secret: [*]const u8 = &default_secret;
    const bitflip = (read64(secret, 16) ^ read64(secret, 24)) +% seed;
    const keyed = input_64 ^ bitflip;

    var result = multiply128(keyed, prime64_1 +% (@as(u64, @intCast(len)) << 2));
    result.high +%= result.low << 1;
    result.low ^= result.high >> 3;
    result.low ^= result.low >> 35;
    result.low *%= prime_mx2;
    result.low ^= result.low >> 28;
    result.high = avalanche(result.high);
    return result;
}

fn hash9to16(seed: u64, input: []const u8) Hash128 {
    const len = input.len;
    const secret: [*]const u8 = &default_secret;
    const bitflip_low = (read64(secret, 32) ^ read64(secret, 40)) -% seed;
    const bitflip_high = (read64(secret, 48) ^ read64(secret, 56)) +% seed;
    const input_low = read64(input.ptr, 0);
    var input_high = read64(input.ptr, len - 8);

    var result = multiply128(input_low ^ input_high ^ bitflip_low, prime64_1);
    result.low +%= (@as(u64, @intCast(len)) - 1) << 54;
    input_high ^= bitflip_high;
    const input_high_low: u32 = @truncate(input_high);
    result.high +%= input_high +% (@as(u64, input_high_low) * (prime32_2 - 1));
    result.low ^= @byteSwap(result.high);

    var final = multiply128(result.low, prime64_2);
    final.high +%= result.high *% prime64_2;
    final.low = avalanche(final.low);
    final.high = avalanche(final.high);
    return final;
}

/// Upstream's `XXH3_mix16B`: two secret-keyed words folded through one
/// widening multiply.
inline fn mix16(input: [*]const u8, secret: [*]const u8, seed: u64) u64 {
    const input_low = read64(input, 0);
    const input_high = read64(input, 8);
    return mul128Fold64(
        input_low ^ (read64(secret, 0) +% seed),
        input_high ^ (read64(secret, 8) -% seed),
    );
}

/// Upstream's `XXH128_mix32B`: mix two 16-byte chunks into both halves.
inline fn mix32(
    acc: Hash128,
    input_1: [*]const u8,
    input_2: [*]const u8,
    secret: [*]const u8,
    seed: u64,
) Hash128 {
    var result = acc;
    result.low +%= mix16(input_1, secret, seed);
    result.low ^= read64(input_2, 0) +% read64(input_2, 8);
    result.high +%= mix16(input_2, secret + 16, seed);
    result.high ^= read64(input_1, 0) +% read64(input_1, 8);
    return result;
}

/// The common close of the 17-to-240-byte routes: fold the two halves, then
/// avalanche the low half and negate the high one's avalanche.
inline fn finalizeMedium(acc: Hash128, len: usize, seed: u64) Hash128 {
    const len_u64: u64 = @intCast(len);
    var result: Hash128 = .{
        .low = acc.low +% acc.high,
        .high = (acc.low *% prime64_1) +%
            (acc.high *% prime64_4) +%
            ((len_u64 -% seed) *% prime64_2),
    };
    result.low = avalanche(result.low);
    result.high = 0 -% avalanche(result.high);
    return result;
}

/// Lengths 17 through 128: a Mum-hash variant that reads both ends of the
/// input at each step.
fn hash17to128(seed: u64, input: []const u8) Hash128 {
    const len = input.len;
    const base = input.ptr;
    const secret: [*]const u8 = &default_secret;
    var acc: Hash128 = .{
        .low = @as(u64, @intCast(len)) *% prime64_1,
        .high = 0,
    };

    if (len > 32) {
        if (len > 64) {
            if (len > 96) {
                acc = mix32(acc, base + 48, base + (len - 64), secret + 96, seed);
            }
            acc = mix32(acc, base + 32, base + (len - 48), secret + 64, seed);
        }
        acc = mix32(acc, base + 16, base + (len - 32), secret + 32, seed);
    }
    acc = mix32(acc, base, base + (len - 16), secret, seed);
    return finalizeMedium(acc, len, seed);
}

/// Lengths 129 through 240: eight fixed rounds, then 32-byte rounds up to
/// the end, then the overlapping last 32 bytes with a negated seed.
fn hash129to240(seed: u64, input: []const u8) Hash128 {
    const len = input.len;
    const base = input.ptr;
    const secret: [*]const u8 = &default_secret;
    var acc: Hash128 = .{
        .low = @as(u64, @intCast(len)) *% prime64_1,
        .high = 0,
    };

    var offset: usize = 32;
    while (offset < 160) : (offset += 32) {
        acc = mix32(
            acc,
            base + (offset - 32),
            base + (offset - 16),
            secret + (offset - 32),
            seed,
        );
    }
    acc.low = avalanche(acc.low);
    acc.high = avalanche(acc.high);

    offset = 160;
    while (offset <= len) : (offset += 32) {
        acc = mix32(
            acc,
            base + (offset - 32),
            base + (offset - 16),
            secret + (midsize_start_offset + offset - 160),
            seed,
        );
    }
    acc = mix32(
        acc,
        base + (len - 16),
        base + (len - 32),
        secret + (secret_min - midsize_last_offset - 16),
        0 -% seed,
    );
    return finalizeMedium(acc, len, seed);
}

/// Lengths above 240: build the seeded secret when needed, run the striped
/// accumulator over full 1024-byte blocks, and merge the eight lanes.
fn hashLong(seed: u64, input: []const u8) Hash128 {
    if (seed == 0) return hashLongSecret(input, &default_secret);
    if (apple_vector and !@inComptime()) {
        // Keep the 192-byte custom secret inside one 16 KiB page so the
        // vector stripe loads never straddle a page boundary.
        const page_size = 16 * 1024;
        var storage: [secret_size + 192]u8 align(16) = undefined;
        const raw_addr = @intFromPtr(&storage);
        const page_offset = raw_addr & (page_size - 1);
        const offset: usize = if (page_offset + secret_size > page_size)
            page_size - page_offset
        else
            0;
        const custom_secret: *[secret_size]u8 = @ptrCast(&storage[offset]);
        deriveSecret(custom_secret, seed);
        return hashLongSecret(input, custom_secret);
    }
    var custom_secret: [secret_size]u8 = undefined;
    deriveSecret(&custom_secret, seed);
    return hashLongSecret(input, &custom_secret);
}

/// Upstream's `XXH3_initCustomSecret_scalar`: add the seed to the low word
/// of each 16-byte secret pair and subtract it from the high word.
fn deriveSecretScalar(out: *[secret_size]u8, seed: u64) void {
    const source: [*]const u8 = &default_secret;
    const target: [*]u8 = out;
    for (0..secret_size / 16) |index| {
        const offset = index * 16;
        write64(target, offset, read64(source, offset) +% seed);
        write64(target, offset + 8, read64(source, offset + 8) -% seed);
    }
}

/// Upstream's `XXH3_initCustomSecret`: add the seed to the low word of each
/// 16-byte secret pair and subtract it from the high word.
fn deriveSecret(out: *[secret_size]u8, seed: u64) void {
    // The comptime evaluator cannot run the inline-asm barriers.
    if (@inComptime()) {
        deriveSecretScalar(out, seed);
        return;
    }
    if (use_aarch64_vector) {
        const target: [*]u8 = out;
        const offsets: Vec2u64 = .{ seed, 0 -% seed };
        var source: [*]const u8 = &default_secret;
        // Keep the default secret load-only: inlined constant folding otherwise
        // turns 192 bytes into a prologue of mov/movk immediates.
        asm volatile (""
            : [source] "+r" (source),
        );
        for (0..secret_size / 16) |index| {
            const offset = index * 16;
            const pair = loadVec2(source + offset) +% offsets;
            write64(target, offset, pair[0]);
            write64(target, offset + 8, pair[1]);
        }
        return;
    }
    if (use_x86_avx512) {
        deriveSecretVec8(out, seed);
        return;
    }
    if (use_x86_avx2) {
        deriveSecretVec4(out, seed);
        return;
    }
    deriveSecretScalar(out, seed);
}

fn deriveSecretVec4(out: *[secret_size]u8, seed: u64) void {
    const target: [*]u8 = out;
    const offsets: Vec4u64 = .{ seed, 0 -% seed, seed, 0 -% seed };
    var source: [*]const u8 = &default_secret;
    // Keep the default secret load-only: inlined constant folding otherwise
    // turns 192 bytes into a prologue of mov/movk immediates.
    asm volatile (""
        : [source] "+r" (source),
    );
    var offset: usize = 0;
    while (offset < secret_size) : (offset += 32) {
        const pair = loadVec4(source + offset) +% offsets;
        storeVec4(target + offset, pair);
    }
}

fn deriveSecretVec8(out: *[secret_size]u8, seed: u64) void {
    const target: [*]u8 = out;
    const offsets: Vec8u64 = .{
        seed, 0 -% seed, seed, 0 -% seed,
        seed, 0 -% seed, seed, 0 -% seed,
    };
    var source: [*]const u8 = &default_secret;
    // Keep the default secret load-only: inlined constant folding otherwise
    // turns 192 bytes into a prologue of mov/movk immediates.
    asm volatile (""
        : [source] "+r" (source),
    );
    var offset: usize = 0;
    while (offset < secret_size) : (offset += 64) {
        const pair = loadVec8(source + offset) +% offsets;
        storeVec8(target + offset, pair);
    }
}

/// One 64-byte stripe into the eight accumulators. The lane's paired
/// accumulator receives the raw input word, and its own receives the
/// 32x32 product with the secret-keyed word.
inline fn accumulateStripe(acc: *[acc_count]u64, input: [*]const u8, secret: [*]const u8) void {
    inline for (0..acc_count) |lane| {
        const data = read64(input, lane * 8);
        const data_key = data ^ read64(secret, lane * 8);
        acc[lane ^ 1] +%= data;
        acc[lane] +%= (data_key & 0xffff_ffff) * (data_key >> 32);
    }
}

fn accumulateStripes(
    acc: *[acc_count]u64,
    input: [*]const u8,
    secret: [*]const u8,
    stripe_count: usize,
) void {
    for (0..stripe_count) |index| {
        accumulateStripe(
            acc,
            input + (index * stripe_len),
            secret + (index * secret_consume_rate),
        );
    }
}

const use_x86_avx512 = builtin.cpu.arch == .x86_64 and
    std.Target.x86.featureSetHas(builtin.cpu.features, .avx512f) and
    builtin.zig_backend == .stage2_llvm;

const use_x86_avx2 = builtin.cpu.arch == .x86_64 and
    std.Target.x86.featureSetHas(builtin.cpu.features, .avx2) and
    builtin.zig_backend == .stage2_llvm and
    !use_x86_avx512;

const Vec2u64 = @Vector(2, u64);
const Vec2u32 = @Vector(2, u32);
const Vec4u64 = @Vector(4, u64);
const Vec4u32 = @Vector(4, u32);
const Vec8u64 = @Vector(8, u64);
const Vec8u32 = @Vector(8, u32);

inline fn loadVec2(p: [*]const u8) Vec2u64 {
    return .{ read64(p, 0), read64(p, 8) };
}

inline fn swapVec2(v: Vec2u64) Vec2u64 {
    return @shuffle(u64, v, undefined, [2]i32{ 1, 0 });
}

// Keeps LLVM from reassociating the accumulation into two updates of the
// loop-carried accumulator. The guarded sum becomes umlal into the swapped
// data, leaving one add on the accumulator's dependency chain per stripe.
inline fn guardVec2(value: Vec2u64) Vec2u64 {
    var out = value;
    asm volatile (""
        : [out] "+w" (out),
    );
    return out;
}

inline fn accumulatePair(acc: Vec2u64, data: Vec2u64, key: Vec2u64) Vec2u64 {
    const data_key = data ^ key;
    const low: Vec2u32 = @truncate(data_key);
    const high: Vec2u32 = @truncate(data_key >> @as(@Vector(2, u6), @splat(32)));
    const product: Vec2u64 = @as(Vec2u64, low) * @as(Vec2u64, high);
    const sum = guardVec2(swapVec2(data) +% product);
    return acc +% sum;
}

inline fn accumulateQuad(
    acc0: *Vec2u64,
    acc1: *Vec2u64,
    data0: Vec2u64,
    data1: Vec2u64,
    key0: Vec2u64,
    key1: Vec2u64,
) void {
    const words0: Vec4u32 = @bitCast(data0 ^ key0);
    const words1: Vec4u32 = @bitCast(data1 ^ key1);
    const low: Vec4u32 = @shuffle(u32, words0, words1, [4]i32{ 0, 2, -1, -3 });
    const high: Vec4u32 = @shuffle(u32, words0, words1, [4]i32{ 1, 3, -2, -4 });
    const product: Vec4u64 = @as(Vec4u64, low) * @as(Vec4u64, high);
    const p0: Vec2u64 = @shuffle(u64, product, undefined, [2]i32{ 0, 1 });
    const p1: Vec2u64 = @shuffle(u64, product, undefined, [2]i32{ 2, 3 });
    acc0.* +%= guardVec2(swapVec2(data0) +% p0);
    acc1.* +%= guardVec2(swapVec2(data1) +% p1);
}

inline fn scrambleVec(acc: Vec2u64, key: Vec2u64) Vec2u64 {
    const shifted = acc >> @as(@Vector(2, u6), @splat(47));
    const mixed = (acc ^ shifted) ^ key;
    if (apple_vector) {
        // AArch64 has no 64-bit lane multiply. Split each lane into its high
        // and low 32-bit halves and widen, as upstream's NEON scramble does.
        const prime32: u32 = @truncate(prime32_1);
        const words: Vec4u32 = @bitCast(mixed);
        const hi_prod: Vec4u32 = words *% @as(Vec4u32, .{ 0, prime32, 0, prime32 });
        const hi64: Vec2u64 = @bitCast(hi_prod);
        const low: Vec2u32 = @truncate(mixed);
        const lo_prod: Vec2u64 = @as(Vec2u64, @as(Vec2u32, low)) *
            @as(Vec2u64, @as(Vec2u32, @splat(prime32)));
        return hi64 +% lo_prod;
    }
    return mixed *% @as(Vec2u64, @splat(prime32_1));
}

inline fn mul32Fold(value: u64) u64 {
    return (value & 0xffff_ffff) * (value >> 32);
}

inline fn scrambleLane(value: u64, key: u64) u64 {
    const mixed = (value ^ (value >> 47)) ^ key;
    return mixed *% prime32_1;
}

const VecAcc = struct {
    q0: Vec2u64,
    q1: Vec2u64,
    pair: Vec2u64,
    lane6: u64,
    lane7: u64,

    inline fn stripe(acc: *VecAcc, input: [*]const u8, secret: [*]const u8) void {
        accumulateQuad(
            &acc.q0,
            &acc.q1,
            loadVec2(input),
            loadVec2(input + 16),
            loadVec2(secret),
            loadVec2(secret + 16),
        );
        acc.pair = accumulatePair(
            acc.pair,
            loadVec2(input + 32),
            loadVec2(secret + 32),
        );
        var data6 = read64(input, 48);
        var data7 = read64(input, 56);
        var key6 = data6 ^ read64(secret, 48);
        var key7 = data7 ^ read64(secret, 56);
        // Keep the two scalar lanes on the scalar pipes: without the barrier
        // LLVM SLP-vectorizes them into a fourth vector pair, saturating the
        // vector pipes that the 6:2 split exists to balance.
        asm volatile (""
            : [d6] "+r" (data6),
              [d7] "+r" (data7),
              [k6] "+r" (key6),
              [k7] "+r" (key7),
        );
        acc.lane7 +%= data6;
        acc.lane6 +%= mul32Fold(key6);
        acc.lane6 +%= data7;
        acc.lane7 +%= mul32Fold(key7);
    }

    inline fn scramble(acc: *VecAcc, secret: [*]const u8) void {
        acc.q0 = scrambleVec(acc.q0, loadVec2(secret));
        acc.q1 = scrambleVec(acc.q1, loadVec2(secret + 16));
        acc.pair = scrambleVec(acc.pair, loadVec2(secret + 32));
        acc.lane6 = scrambleLane(acc.lane6, read64(secret, 48));
        acc.lane7 = scrambleLane(acc.lane7, read64(secret, 56));
    }
};

/// Lengths above 240, vectorized on AArch64: six lanes stay in vector
/// registers and two run on scalar pipes.
fn hashLongSecretVector(input: []const u8, secret: *const [secret_size]u8) Hash128 {
    const len = input.len;
    const base = input.ptr;
    const secret_ptr: [*]const u8 = secret;

    const stripes_per_block = (secret_size - stripe_len) / secret_consume_rate;
    const block_len = stripe_len * stripes_per_block;
    const block_count = (len - 1) / block_len;

    var acc: VecAcc = .{
        .q0 = .{ init_acc[0], init_acc[1] },
        .q1 = .{ init_acc[2], init_acc[3] },
        .pair = .{ init_acc[4], init_acc[5] },
        .lane6 = init_acc[6],
        .lane7 = init_acc[7],
    };

    for (0..block_count) |block| {
        const block_input = base + (block * block_len);
        var stripe: usize = 0;
        while (stripe < stripes_per_block) : (stripe += 4) {
            inline for (0..4) |offset| {
                const index = stripe + offset;
                acc.stripe(
                    block_input + (index * stripe_len),
                    secret_ptr + (index * secret_consume_rate),
                );
            }
        }
        acc.scramble(secret_ptr + (secret_size - stripe_len));
    }

    const stripe_count = ((len - 1) - (block_len * block_count)) / stripe_len;
    const tail_input = base + (block_count * block_len);
    for (0..stripe_count) |stripe| {
        acc.stripe(
            tail_input + (stripe * stripe_len),
            secret_ptr + (stripe * secret_consume_rate),
        );
    }
    acc.stripe(
        base + (len - stripe_len),
        secret_ptr + (secret_size - stripe_len - secret_lastacc_start),
    );

    const lanes: [acc_count]u64 = .{
        acc.q0[0],   acc.q0[1],   acc.q1[0], acc.q1[1],
        acc.pair[0], acc.pair[1], acc.lane6, acc.lane7,
    };
    const len_u64: u64 = @intCast(len);
    return .{
        .low = mergeAccs(
            &lanes,
            secret_ptr + secret_mergeaccs_start,
            len_u64 *% prime64_1,
        ),
        .high = mergeAccs(
            &lanes,
            secret_ptr + (secret_size - stripe_len - secret_mergeaccs_start),
            ~(len_u64 *% prime64_2),
        ),
    };
}

inline fn loadVec4(p: [*]const u8) Vec4u64 {
    return @as(*align(1) const Vec4u64, @ptrCast(p)).*;
}

inline fn storeVec4(p: [*]u8, value: Vec4u64) void {
    @as(*align(1) Vec4u64, @ptrCast(p)).* = value;
}

inline fn swapPairs4(v: Vec4u64) Vec4u64 {
    return @shuffle(u64, v, undefined, [4]i32{ 1, 0, 3, 2 });
}

inline fn mul32Vec4(a: Vec4u64, b: Vec4u64) Vec4u64 {
    const a_low: Vec4u32 = @truncate(a);
    const b_low: Vec4u32 = @truncate(b);
    return @as(Vec4u64, a_low) * @as(Vec4u64, b_low);
}

inline fn multiplyFoldVec4(data_key: Vec4u64) Vec4u64 {
    const high = data_key >> @as(@Vector(4, u6), @splat(32));
    return mul32Vec4(data_key, high);
}

inline fn scrambleVec4(acc: Vec4u64, key: Vec4u64) Vec4u64 {
    const shifted = acc >> @as(@Vector(4, u6), @splat(47));
    const mixed = (acc ^ shifted) ^ key;
    const prime: Vec4u64 = @splat(prime32_1);
    const high = mixed >> @as(@Vector(4, u6), @splat(32));
    const low_product = mul32Vec4(mixed, prime);
    const high_product = mul32Vec4(high, prime) << @as(@Vector(4, u6), @splat(32));
    return low_product +% high_product;
}

const Vec4Acc = struct {
    low_lanes: Vec4u64,
    high_lanes: Vec4u64,

    inline fn stripe(acc: *Vec4Acc, input: [*]const u8, secret: [*]const u8) void {
        const data_low = loadVec4(input);
        const key_low = loadVec4(secret);
        const data_high = loadVec4(input + 32);
        const key_high = loadVec4(secret + 32);
        acc.low_lanes +%= swapPairs4(data_low) +% multiplyFoldVec4(data_low ^ key_low);
        acc.high_lanes +%= swapPairs4(data_high) +% multiplyFoldVec4(data_high ^ key_high);
    }

    inline fn scramble(acc: *Vec4Acc, secret: [*]const u8) void {
        acc.low_lanes = scrambleVec4(acc.low_lanes, loadVec4(secret));
        acc.high_lanes = scrambleVec4(acc.high_lanes, loadVec4(secret + 32));
    }
};

/// Lengths above 240, vectorized on x86 with AVX2: four lanes per vector,
/// both pairs in registers across the 1024-byte block.
fn hashLongSecretVectorAvx2(input: []const u8, secret: *const [secret_size]u8) Hash128 {
    const len = input.len;
    const base = input.ptr;
    const secret_ptr: [*]const u8 = secret;

    const stripes_per_block = (secret_size - stripe_len) / secret_consume_rate;
    const block_len = stripe_len * stripes_per_block;
    const block_count = (len - 1) / block_len;

    var acc: Vec4Acc = .{
        .low_lanes = .{ init_acc[0], init_acc[1], init_acc[2], init_acc[3] },
        .high_lanes = .{ init_acc[4], init_acc[5], init_acc[6], init_acc[7] },
    };

    for (0..block_count) |block| {
        const block_input = base + (block * block_len);
        var stripe: usize = 0;
        while (stripe < stripes_per_block) : (stripe += 4) {
            inline for (0..4) |offset| {
                const index = stripe + offset;
                acc.stripe(
                    block_input + (index * stripe_len),
                    secret_ptr + (index * secret_consume_rate),
                );
            }
        }
        acc.scramble(secret_ptr + (secret_size - stripe_len));
    }

    const stripe_count = ((len - 1) - (block_len * block_count)) / stripe_len;
    const tail_input = base + (block_count * block_len);
    for (0..stripe_count) |index| {
        acc.stripe(
            tail_input + (index * stripe_len),
            secret_ptr + (index * secret_consume_rate),
        );
    }
    acc.stripe(
        base + (len - stripe_len),
        secret_ptr + (secret_size - stripe_len - secret_lastacc_start),
    );

    var lanes: [acc_count]u64 = .{
        acc.low_lanes[0],  acc.low_lanes[1],  acc.low_lanes[2],  acc.low_lanes[3],
        acc.high_lanes[0], acc.high_lanes[1], acc.high_lanes[2], acc.high_lanes[3],
    };
    var lanes_ptr: *const [acc_count]u64 = &lanes;
    var secret_local: [*]const u8 = secret_ptr;
    // Keep the merge scalar: unaligned secret reads and extracted vector lanes
    // otherwise let LLVM SLP-vectorize the multiply chain.
    asm volatile (""
        : [lanes] "+r" (lanes_ptr),
          [secret] "+r" (secret_local),
    );
    const len_u64: u64 = @intCast(len);
    return .{
        .low = mergeAccs(
            lanes_ptr,
            secret_local + secret_mergeaccs_start,
            len_u64 *% prime64_1,
        ),
        .high = mergeAccs(
            lanes_ptr,
            secret_local + (secret_size - stripe_len - secret_mergeaccs_start),
            ~(len_u64 *% prime64_2),
        ),
    };
}

inline fn loadVec8(p: [*]const u8) Vec8u64 {
    return @as(*align(1) const Vec8u64, @ptrCast(p)).*;
}

inline fn storeVec8(p: [*]u8, value: Vec8u64) void {
    @as(*align(1) Vec8u64, @ptrCast(p)).* = value;
}

inline fn swapPairs8(v: Vec8u64) Vec8u64 {
    return @shuffle(u64, v, undefined, [8]i32{ 1, 0, 3, 2, 5, 4, 7, 6 });
}

inline fn mul32Vec8(a: Vec8u64, b: Vec8u64) Vec8u64 {
    const a_low: Vec8u32 = @truncate(a);
    const b_low: Vec8u32 = @truncate(b);
    return @as(Vec8u64, a_low) * @as(Vec8u64, b_low);
}

inline fn multiplyFoldVec8(data_key: Vec8u64) Vec8u64 {
    const high = data_key >> @as(@Vector(8, u6), @splat(32));
    return mul32Vec8(data_key, high);
}

inline fn scrambleVec8(acc: Vec8u64, key: Vec8u64) Vec8u64 {
    const shifted = acc >> @as(@Vector(8, u6), @splat(47));
    const mixed = (acc ^ shifted) ^ key;
    const prime: Vec8u64 = @splat(prime32_1);
    const high = mixed >> @as(@Vector(8, u6), @splat(32));
    const low_product = mul32Vec8(mixed, prime);
    const high_product = mul32Vec8(high, prime) << @as(@Vector(8, u6), @splat(32));
    return low_product +% high_product;
}

const Vec8Acc = struct {
    lanes: Vec8u64,

    inline fn stripe(acc: *Vec8Acc, input: [*]const u8, secret: [*]const u8) void {
        const data = loadVec8(input);
        const key = loadVec8(secret);
        acc.lanes +%= swapPairs8(data) +% multiplyFoldVec8(data ^ key);
    }

    inline fn scramble(acc: *Vec8Acc, secret: [*]const u8) void {
        acc.lanes = scrambleVec8(acc.lanes, loadVec8(secret));
    }
};

/// Lengths above 240, vectorized on x86 with AVX-512F: all eight lanes in
/// one vector register across the 1024-byte block.
fn hashLongSecretVectorAvx512(input: []const u8, secret: *const [secret_size]u8) Hash128 {
    const len = input.len;
    const base = input.ptr;
    const secret_ptr: [*]const u8 = secret;

    const stripes_per_block = (secret_size - stripe_len) / secret_consume_rate;
    const block_len = stripe_len * stripes_per_block;
    const block_count = (len - 1) / block_len;

    var acc: Vec8Acc = .{
        .lanes = .{
            init_acc[0], init_acc[1], init_acc[2], init_acc[3],
            init_acc[4], init_acc[5], init_acc[6], init_acc[7],
        },
    };

    for (0..block_count) |block| {
        const block_input = base + (block * block_len);
        var stripe: usize = 0;
        while (stripe < stripes_per_block) : (stripe += 4) {
            inline for (0..4) |offset| {
                const index = stripe + offset;
                acc.stripe(
                    block_input + (index * stripe_len),
                    secret_ptr + (index * secret_consume_rate),
                );
            }
        }
        acc.scramble(secret_ptr + (secret_size - stripe_len));
    }

    const stripe_count = ((len - 1) - (block_len * block_count)) / stripe_len;
    const tail_input = base + (block_count * block_len);
    for (0..stripe_count) |index| {
        acc.stripe(
            tail_input + (index * stripe_len),
            secret_ptr + (index * secret_consume_rate),
        );
    }
    acc.stripe(
        base + (len - stripe_len),
        secret_ptr + (secret_size - stripe_len - secret_lastacc_start),
    );

    var lanes: [acc_count]u64 = .{
        acc.lanes[0], acc.lanes[1], acc.lanes[2], acc.lanes[3],
        acc.lanes[4], acc.lanes[5], acc.lanes[6], acc.lanes[7],
    };
    var lanes_ptr: *const [acc_count]u64 = &lanes;
    var secret_local: [*]const u8 = secret_ptr;
    // Keep the merge scalar: unaligned secret reads and extracted vector lanes
    // otherwise let LLVM SLP-vectorize the multiply chain.
    asm volatile (""
        : [lanes] "+r" (lanes_ptr),
          [secret] "+r" (secret_local),
    );
    const len_u64: u64 = @intCast(len);
    return .{
        .low = mergeAccs(
            lanes_ptr,
            secret_local + secret_mergeaccs_start,
            len_u64 *% prime64_1,
        ),
        .high = mergeAccs(
            lanes_ptr,
            secret_local + (secret_size - stripe_len - secret_mergeaccs_start),
            ~(len_u64 *% prime64_2),
        ),
    };
}

/// Mix the accumulators down after each full block: shift each lane, XOR
/// the private secret, and multiply by the 32-bit prime.
fn scramble(acc: *[acc_count]u64, secret: [*]const u8) void {
    for (0..acc_count) |lane| {
        var value = acc[lane];
        value ^= value >> 47;
        value ^= read64(secret, lane * 8);
        value *%= prime32_1;
        acc[lane] = value;
    }
}

/// Fold the eight accumulators into one 64-bit half.
fn mergeAccs(acc: *const [acc_count]u64, secret: [*]const u8, start: u64) u64 {
    var result = start;
    for (0..4) |index| {
        const low = acc[2 * index] ^ read64(secret, 16 * index);
        const high = acc[2 * index + 1] ^ read64(secret, 16 * index + 8);
        result +%= mul128Fold64(low, high);
    }
    return avalanche(result);
}

fn hashLongSecret(input: []const u8, secret: *const [secret_size]u8) Hash128 {
    // The comptime evaluator cannot run the inline-asm barriers.
    if (@inComptime()) return hashLongSecretScalar(input, secret);
    if (use_aarch64_vector) return hashLongSecretVector(input, secret);
    if (use_x86_avx512) return hashLongSecretVectorAvx512(input, secret);
    if (use_x86_avx2) return hashLongSecretVectorAvx2(input, secret);
    return hashLongSecretScalar(input, secret);
}

fn hashLongSecretScalar(input: []const u8, secret: *const [secret_size]u8) Hash128 {
    const len = input.len;
    const base = input.ptr;
    const secret_ptr: [*]const u8 = secret;
    var acc = init_acc;

    const stripes_per_block = (secret_size - stripe_len) / secret_consume_rate;
    const block_len = stripe_len * stripes_per_block;
    const block_count = (len - 1) / block_len;
    for (0..block_count) |index| {
        accumulateStripes(
            &acc,
            base + (index * block_len),
            secret_ptr,
            stripes_per_block,
        );
        scramble(&acc, secret_ptr + (secret_size - stripe_len));
    }

    const stripe_count = ((len - 1) - (block_len * block_count)) / stripe_len;
    accumulateStripes(
        &acc,
        base + (block_count * block_len),
        secret_ptr,
        stripe_count,
    );
    accumulateStripe(
        &acc,
        base + (len - stripe_len),
        secret_ptr + (secret_size - stripe_len - secret_lastacc_start),
    );

    const len_u64: u64 = @intCast(len);
    return .{
        .low = mergeAccs(
            &acc,
            secret_ptr + secret_mergeaccs_start,
            len_u64 *% prime64_1,
        ),
        .high = mergeAccs(
            &acc,
            secret_ptr + (secret_size - stripe_len - secret_mergeaccs_start),
            ~(len_u64 *% prime64_2),
        ),
    };
}

const test_data_len = 16 * 1024;

const test_data: [test_data_len]u8 = blk: {
    @setEvalBranchQuota(100_000);
    var data: [test_data_len]u8 = undefined;
    var state: u64 = 0x2545f4914f6a03d5;
    for (&data) |*byte| {
        state = state *% 6364136223846793005 +% 1442695040888963407;
        byte.* = @truncate(state >> 32);
    }
    break :blk data;
};

const golden_seed: u64 = 0x9e37_79b9_7f4a_7c15;

// Known-answer vectors produced by libxxhash 0.8.4's
// `XXH3_128bits_withSeed` over ASCII strings and the same comptime LCG
// corpus the other tests use.
test "known vectors" {
    try testing.expectEqual(
        @as(u128, 0x99aa06d3014798d86001c324468d497f),
        hash(0, ""),
    );
    try testing.expectEqual(
        @as(u128, 0xa96faf705af16834e6c632b61e964e1f),
        hash(0, "a"),
    );
    try testing.expectEqual(
        @as(u128, 0x06b05ab6733a618578af5f94892f3950),
        hash(0, "abc"),
    );
    try testing.expectEqual(
        @as(u128, 0x61b3e18164feea0ee19e0538654da125),
        hash(golden_seed, "123456789"),
    );
    try testing.expectEqual(
        @as(u128, 0xade2b2886b80787bbb5ca743b534f2fa),
        hash(0, "Hello, world!"),
    );
    try testing.expectEqual(
        @as(u128, 0x9f1b94c1fbf50df9d06b1268fd064a67),
        hash(golden_seed, "Hello, world!"),
    );
}

test "route vectors match libxxhash" {
    const Vector = struct { seed: u64, len: usize, expected: u128 };
    const vectors = [_]Vector{
        .{ .seed = 0, .len = 4, .expected = 0x353f27937a735e88791eddea7d3addc4 },
        .{ .seed = 0, .len = 8, .expected = 0xd23830f4149b4e9298ed6c9b1e69289b },
        .{ .seed = 0, .len = 9, .expected = 0x4cd93275570543f14e05a2c30b4e0df5 },
        .{ .seed = 0, .len = 16, .expected = 0xc7df6f85860b3f72dfe35ce0786636d6 },
        .{ .seed = golden_seed, .len = 16, .expected = 0xb56b7540d0f844edbdf76dc13e94f940 },
        .{ .seed = 0, .len = 17, .expected = 0x6f371d1c6ca2364e153227e29c9eaeb5 },
        .{ .seed = golden_seed, .len = 17, .expected = 0x2c82d20169cb724a6b9b648e1ed6f1c6 },
        .{ .seed = 0, .len = 128, .expected = 0x4ca2405128d756681be663e69bfca9bf },
        .{ .seed = golden_seed, .len = 128, .expected = 0x0586e2bd1734afc5f99deefa1f1ed544 },
        .{ .seed = 0, .len = 129, .expected = 0x6b3021a2651dfa80de4e53908a23d8a1 },
        .{ .seed = golden_seed, .len = 129, .expected = 0x0703c557074761403fb87dff5232e1ed },
        .{ .seed = 0, .len = 240, .expected = 0x7e7feaaeb73ad4c16c9bc9cbdde8e4e0 },
        .{ .seed = golden_seed, .len = 240, .expected = 0xb189aa38638cfdf3fe2592382784dd29 },
        .{ .seed = 0, .len = 241, .expected = 0x795ba1857e5dfca289dede6f45e6cd0e },
        .{ .seed = golden_seed, .len = 241, .expected = 0x6f739bb18d486d3cb676ed303eed07e5 },
        .{ .seed = 0, .len = 1024, .expected = 0x3aa6696b7355d56036e5ee215f68818a },
        .{ .seed = golden_seed, .len = 1024, .expected = 0x10b5be6df0f47aa64690e778faefb6a1 },
        .{ .seed = 0, .len = 1025, .expected = 0x97d4a2dd9dda244691b9ef9bfd0787d9 },
        .{ .seed = golden_seed, .len = 1025, .expected = 0x6c9c56067963a5fa04dd250da3545e22 },
    };
    for (vectors) |vector| {
        try testing.expectEqual(vector.expected, hash(vector.seed, test_data[0..vector.len]));
    }
}

/// Every route boundary and the tail reads around each one.
const boundary_lens = [_]usize{
    0,    1,             2,   3,   4,   7,   8,   9,   15,  16,  17,   31,   32,   33,
    63,   64,            65,  95,  96,  97,  127, 128, 129, 143, 144,  159,  160,  191,
    192,  223,           224, 239, 240, 241, 255, 256, 319, 320, 1023, 1024, 1025, 1088,
    2048, test_data_len,
};

const seed_table = [_]u64{
    0,
    1,
    2,
    3,
    golden_seed,
    0xffff_ffff_ffff_ffff,
};

test "seed sensitivity" {
    for ([_][]const u8{
        "",
        "a",
        test_data[0..4],
        test_data[0..16],
        test_data[0..17],
        test_data[0..128],
        test_data[0..129],
        test_data[0..240],
        test_data[0..241],
        test_data[0..1024],
    }) |input| {
        var hashes: [seed_table.len]u128 = undefined;
        for (seed_table, 0..) |seed, index| hashes[index] = hash(seed, input);
        for (hashes, 0..) |first, i| {
            for (hashes[i + 1 ..]) |second| try testing.expect(first != second);
        }
    }
}

test "boundary length inputs have no collisions" {
    var hashes: [boundary_lens.len]u128 = undefined;
    for (boundary_lens, 0..) |len, index| {
        hashes[index] = hash(0, test_data[0..len]);
    }
    for (hashes, 0..) |first, i| {
        for (hashes[i + 1 ..]) |second| try testing.expect(first != second);
    }
}

test "unaligned inputs match aligned copies" {
    const lens = [_]usize{ 1, 3, 8, 16, 17, 128, 129, 240, 241, 1024 };
    var aligned: [1024]u8 align(64) = undefined;
    for (1..16) |offset| {
        for (lens) |len| {
            const bytes = test_data[offset..][0..len];
            @memcpy(aligned[0..len], bytes);
            for ([_]u64{ 0, golden_seed }) |seed| {
                try testing.expectEqual(
                    hash(seed, aligned[0..len]),
                    hash(seed, bytes),
                );
            }
        }
    }
}

test "comptime and runtime agree" {
    @setEvalBranchQuota(10_000_000);
    const lens = [_]usize{ 0, 1, 4, 16, 17, 128, 129, 240, 241, 1024 };
    const seeds = [_]u64{ 0, golden_seed };
    inline for (lens) |len| {
        const input: []const u8 = test_data[0..len];
        inline for (seeds) |seed| {
            try testing.expectEqual(comptime hash(seed, input), hash(seed, input));
        }
    }
}
