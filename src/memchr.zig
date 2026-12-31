//! Byte search for one, two, or three exact byte values.
//!
//! `std.mem.findScalarPos` and `std.mem.countScalar` already vectorize one
//! byte, and `stdx.mem.findAny` vectorizes forward scans for any number of
//! byte values. `stdx.mem.findScalarLast` vectorizes a one-byte reverse scan.
//! This module delegates those paths and adds `rfind2` and `rfind3`, the
//! two- and three-byte reverse scans that std and `stdx.mem` leave scalar.
//! Every result is an exact offset: no ASCII folding, no candidate mask to
//! verify, and no false positives. A duplicate needle is harmless and still
//! reports the first or last matching byte.
//!
//! The reverse block width comes from `std.simd.suggestVectorLength` at
//! compile time. There is no CPUID probe and no indirect call: a target with
//! vector support gets its block width, and a target without it gets the
//! scalar tail alone. The block kernel is adapted from `aho-corasick`'s
//! `Prefilter.zig`; see `THIRD_PARTY.md`.

const std = @import("std");
const mem = std.mem;
const simd = std.simd;
const testing = std.testing;

const memx = @import("mem.zig");

/// Return the index of the first byte in `haystack` equal to `needle`, or
/// null when no byte matches.
pub fn find(haystack: []const u8, needle: u8) ?usize {
    return mem.findScalar(u8, haystack, needle);
}

/// Return the index of the first byte in `haystack` equal to either `a` or
/// `b`, or null when no byte matches.
pub fn find2(haystack: []const u8, a: u8, b: u8) ?usize {
    return memx.findAny(u8, haystack, &.{ a, b });
}

/// Return the index of the first byte in `haystack` equal to `a`, `b`, or
/// `c`, or null when no byte matches.
pub fn find3(haystack: []const u8, a: u8, b: u8, c: u8) ?usize {
    return memx.findAny(u8, haystack, &.{ a, b, c });
}

/// Return the index of the last byte in `haystack` equal to `needle`, or
/// null when no byte matches.
pub fn rfind(haystack: []const u8, needle: u8) ?usize {
    return memx.findScalarLast(u8, haystack, needle);
}

/// Return the index of the last byte in `haystack` equal to `a` or `b`, or
/// null when no byte matches.
pub fn rfind2(haystack: []const u8, a: u8, b: u8) ?usize {
    return rfindN(2, haystack, .{ a, b });
}

/// Return the index of the last byte in `haystack` equal to `a`, `b`, or `c`,
/// or null when no byte matches.
pub fn rfind3(haystack: []const u8, a: u8, b: u8, c: u8) ?usize {
    return rfindN(3, haystack, .{ a, b, c });
}

/// Return how many bytes in `haystack` equal `needle`.
pub fn count(haystack: []const u8, needle: u8) usize {
    return mem.countScalar(u8, haystack, needle);
}

fn rfindN(comptime needle_count: usize, haystack: []const u8, needles: [needle_count]u8) ?usize {
    var end = haystack.len;
    if (simd.suggestVectorLength(u8)) |width| {
        const Vec = @Vector(width, u8);
        const Mask = @Int(.unsigned, width);
        while (end >= width) : (end -= width) {
            const chunk: Vec = haystack[end - width ..][0..width].*;
            const Matches = @Vector(width, bool);
            var matches: Matches = @splat(false);
            inline for (needles) |needle| {
                matches = matches | (chunk == @as(Vec, @splat(needle)));
            }
            const mask: Mask = @bitCast(matches);
            if (mask != 0) return end - 1 - @clz(mask);
        }
    }
    while (end > 0) {
        end -= 1;
        const byte = haystack[end];
        inline for (needles) |needle| {
            if (byte == needle) return end;
        }
    }
    return null;
}

test "all byte values are exact" {
    var present: [512]u8 = undefined;
    for (&present, 0..) |*byte, i| byte.* = @truncate(i);
    var low: [512]u8 = undefined;
    for (&low, 0..) |*byte, i| byte.* = @truncate(i % 128);
    var high: [512]u8 = undefined;
    for (&high, 0..) |*byte, i| byte.* = @truncate(128 + i % 128);

    for (0..256) |value| {
        const needle: u8 = @truncate(value);
        const other: u8 = @truncate(value ^ 0xff);
        const third: u8 = @truncate(value ^ 0x55);
        const absent = if (value < 128) high[0..] else low[0..];

        try testing.expectEqual(@as(?usize, value), find(present[0..], needle));
        try testing.expectEqual(findScalar(needle, present[0..]), find(present[0..], needle));
        try testing.expectEqual(@as(?usize, null), find(absent, needle));
        try testing.expectEqual(findScalar(needle, absent), find(absent, needle));

        const pair_a = @min(needle, other);
        const pair_b = @max(needle, other);
        try testing.expectEqual(
            found2(pair_a, pair_b, present[0..]),
            find2(present[0..], pair_a, pair_b),
        );
        try testing.expectEqual(found2(pair_a, pair_b, absent), find2(absent, pair_a, pair_b));
        try testing.expectEqual(find2(present[0..], needle, needle), find(present[0..], needle));

        const triple_a = @min(pair_a, third);
        const triple_c = @max(pair_b, third);
        try testing.expectEqual(
            found3(triple_a, third, triple_c, present[0..]),
            find3(present[0..], triple_a, third, triple_c),
        );
        try testing.expectEqual(
            found3(triple_a, third, triple_c, absent),
            find3(absent, triple_a, third, triple_c),
        );
        try testing.expectEqual(
            find3(present[0..], needle, needle, needle),
            find(present[0..], needle),
        );

        try testing.expectEqual(
            @as(?usize, 256 + value),
            rfind(present[0..], needle),
        );
        try testing.expectEqual(rfindScalar(needle, present[0..]), rfind(present[0..], needle));
        try testing.expectEqual(@as(?usize, null), rfind(absent, needle));
        try testing.expectEqual(
            rfind2(present[0..], pair_a, pair_b),
            rfind2Scalar(pair_a, pair_b, present[0..]),
        );
        try testing.expectEqual(
            rfind2(present[0..], needle, needle),
            rfind(present[0..], needle),
        );
        try testing.expectEqual(
            rfind3(present[0..], triple_a, third, triple_c),
            rfind3Scalar(triple_a, third, triple_c, present[0..]),
        );
        try testing.expectEqual(
            rfind3(present[0..], needle, needle, needle),
            rfind(present[0..], needle),
        );

        const expected = count: {
            var n: usize = 0;
            for (present[0..]) |byte| n += @intFromBool(byte == needle);
            break :count n;
        };
        try testing.expectEqual(expected, count(present[0..], needle));
        var absent_count: usize = 0;
        for (absent) |byte| absent_count += @intFromBool(byte == needle);
        try testing.expectEqual(absent_count, count(absent, needle));
    }
}

test "tails, offsets, and duplicates" {
    var buf: [160]u8 = undefined;
    for (&buf, 0..) |*byte, i| byte.* = @truncate(0x80 + i % 64);

    for (0..buf.len + 1) |len| {
        const slice = buf[0..len];
        for (0..len) |offset| {
            slice[offset] = 0x00;
            try testing.expectEqual(@as(?usize, offset), find(slice, 0x00));
            try testing.expectEqual(@as(?usize, offset), find2(slice, 0x00, 0x00));
            try testing.expectEqual(@as(?usize, offset), find3(slice, 0x00, 0x00, 0x00));
            try testing.expectEqual(findScalar(0x00, slice), find(slice, 0x00));
            try testing.expectEqual(found2(0x00, 0x00, slice), find2(slice, 0x00, 0x00));
            try testing.expectEqual(
                found3(0x00, 0x00, 0x00, slice),
                find3(slice, 0x00, 0x00, 0x00),
            );
            slice[offset] = 0x01;
            try testing.expectEqual(@as(?usize, offset), find2(slice, 0x00, 0x01));
            try testing.expectEqual(@as(?usize, offset), find3(slice, 0x01, 0x01, 0x00));
            try testing.expectEqual(found2(0x00, 0x01, slice), find2(slice, 0x00, 0x01));
            try testing.expectEqual(
                found3(0x01, 0x00, 0x01, slice),
                find3(slice, 0x01, 0x00, 0x01),
            );
            slice[offset] = @truncate(0x80 + offset % 64);
        }
        for (0..len) |offset| {
            slice[offset] = 0x02;
            try testing.expectEqual(@as(?usize, offset), rfind(slice, 0x02));
            try testing.expectEqual(@as(?usize, offset), rfind2(slice, 0x02, 0x02));
            try testing.expectEqual(@as(?usize, offset), rfind3(slice, 0x02, 0x02, 0x02));
            try testing.expectEqual(rfindScalar(0x02, slice), rfind(slice, 0x02));
            slice[offset] = 0x03;
            try testing.expectEqual(@as(?usize, offset), rfind2(slice, 0x02, 0x03));
            try testing.expectEqual(@as(?usize, offset), rfind3(slice, 0x03, 0x03, 0x02));
            try testing.expectEqual(rfind2Scalar(0x02, 0x03, slice), rfind2(slice, 0x02, 0x03));
            try testing.expectEqual(
                rfind3Scalar(0x03, 0x02, 0x03, slice),
                rfind3(slice, 0x03, 0x03, 0x02),
            );
            slice[offset] = @truncate(0x80 + offset % 64);
        }
        try testing.expectEqual(@as(?usize, null), find3(slice, 0x00, 0x01, 0x02));
        try testing.expectEqual(@as(?usize, null), rfind3(slice, 0x00, 0x01, 0x02));
    }
}

test "exact bytes, not folded or approximated" {
    const text = "Alpha beta GAMMA alpha\x00\x01\x02";
    try testing.expectEqual(@as(?usize, 0), find(text, 'A'));
    try testing.expectEqual(@as(?usize, 6), find(text, 'b'));
    try testing.expectEqual(@as(?usize, null), find(text, 'z'));
    try testing.expectEqual(@as(?usize, 0), find3(text, 'A', 'a', 'x'));
    try testing.expectEqual(@as(?usize, 6), find3(text, 'b', 'B', 'z'));
    try testing.expectEqual(@as(?usize, 22), find3(text, 0x00, 0x01, 0x02));
    try testing.expectEqual(@as(?usize, 21), rfind(text, 'a'));
    try testing.expectEqual(@as(?usize, 24), rfind3(text, 0x00, 0x01, 0x02));
    try testing.expectEqual(4, count(text, 'a'));
    try testing.expectEqual(1, count(text, 0x00));
}

fn findScalar(needle: u8, haystack: []const u8) ?usize {
    for (haystack, 0..) |byte, i| {
        if (byte == needle) return i;
    }
    return null;
}

fn rfindScalar(needle: u8, haystack: []const u8) ?usize {
    var i = haystack.len;
    while (i > 0) {
        i -= 1;
        if (haystack[i] == needle) return i;
    }
    return null;
}

fn found2(a: u8, b: u8, haystack: []const u8) ?usize {
    for (haystack, 0..) |byte, i| {
        if (byte == a or byte == b) return i;
    }
    return null;
}

fn found3(a: u8, b: u8, c: u8, haystack: []const u8) ?usize {
    for (haystack, 0..) |byte, i| {
        if (byte == a or byte == b or byte == c) return i;
    }
    return null;
}

fn rfind2Scalar(a: u8, b: u8, haystack: []const u8) ?usize {
    var i = haystack.len;
    while (i > 0) {
        i -= 1;
        if (haystack[i] == a or haystack[i] == b) return i;
    }
    return null;
}

fn rfind3Scalar(a: u8, b: u8, c: u8, haystack: []const u8) ?usize {
    var i = haystack.len;
    while (i > 0) {
        i -= 1;
        if (haystack[i] == a or haystack[i] == b or haystack[i] == c) return i;
    }
    return null;
}
