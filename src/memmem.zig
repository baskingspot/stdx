//! Exact substring search with a linear worst-case.
//!
//! `std.mem.find` uses Boyer-Moore-Horspool on large inputs. Its skip table is
//! fast on random bytes and quadratic on periodic adversaries: a run of one
//! byte with a final mismatch can force a long compare at every position.
//! This module uses the Crochemore-Perrin Two-Way algorithm, so the worst
//! case is O(haystack.len + needle.len) for every byte pattern. The search
//! uses the canonical short-period and long-period branches, so the critical
//! factorization and period take two words and the search allocates nothing.
//!
//! `find` and `rfind` are one-shot. `Finder` computes the factorization once
//! and borrows the needle, so a search loop over many haystacks does no
//! preprocessing per call. The right part starts at a single anchor byte, and
//! a byte scan skips alignments where that anchor does not match. There is no
//! runtime CPU dispatch and no read past either slice.
//!
//! Bytes are opaque. No encoding, case folding, or normalization runs, and an
//! empty needle matches at 0 in `find` and at `haystack.len` in `rfind`.

const std = @import("std");
const assert = std.debug.assert;
const mem = std.mem;
const testing = std.testing;

const scans = @import("mem.zig");

const Direction = enum { forward, backward };
const Order = enum { ascending, descending };
const Strategy = enum { short_period, long_period };

const Factor = struct {
    crit: usize,
    period: usize,
};

/// A reusable searcher for one needle.
///
/// The finder borrows `needle`; the bytes must stay alive and unchanged while
/// the finder is used. `init` computes the critical factorization once, and
/// every `find` call reuses it without allocating or mutating the finder.
pub const Finder = struct {
    needle: []const u8,
    crit: usize,
    period: usize,

    /// Build a finder that searches for `needle`.
    pub fn init(needle: []const u8) Finder {
        if (needle.len < 2) {
            return .{ .needle = needle, .crit = 0, .period = 1 };
        }
        const factor = factorize(needle, .forward);
        return .{ .needle = needle, .crit = factor.crit, .period = factor.period };
    }

    /// Return the first index where `needle` occurs in `haystack`, or null.
    ///
    /// An empty needle matches at 0. The search is linear in the length of
    /// the haystack and leaves the finder unchanged.
    pub fn find(self: Finder, haystack: []const u8) ?usize {
        const needle = self.needle;
        if (needle.len == 0) return 0;
        if (needle.len > haystack.len) return null;
        if (needle.len == 1) return findByte(haystack, needle[0]);
        return search(.forward, haystack, needle, self.crit, self.period);
    }
};

/// Return the first index where `needle` occurs in `haystack`, or null.
///
/// An empty needle matches at 0. Bytes are exact and the search is linear in
/// the haystack and needle lengths, including periodic inputs.
pub fn find(haystack: []const u8, needle: []const u8) ?usize {
    if (needle.len == 0) return 0;
    if (needle.len > haystack.len) return null;
    if (needle.len == 1) return findByte(haystack, needle[0]);
    const finder: Finder = .init(needle);
    return finder.find(haystack);
}

/// Return the last index where `needle` occurs in `haystack`, or null.
///
/// An empty needle matches at `haystack.len`. Bytes are exact and the search
/// is linear in the haystack and needle lengths, including periodic inputs.
pub fn rfind(haystack: []const u8, needle: []const u8) ?usize {
    if (needle.len == 0) return haystack.len;
    if (needle.len > haystack.len) return null;
    if (needle.len == 1) return findByteBackward(haystack, needle[0]);
    const factor = factorize(needle, .backward);
    return search(.backward, haystack, needle, factor.crit, factor.period);
}

/// The byte at `index` in the needle or haystack, read in the search
/// direction. A backward search compares the reversed halves of both slices
/// without copying either one.
inline fn viewByte(slice: []const u8, comptime direction: Direction, index: usize) u8 {
    return switch (direction) {
        .forward => slice[index],
        .backward => slice[slice.len - 1 - index],
    };
}

/// The maximal suffix of `needle` under `order`, with its period.
///
/// `base` is the start of the maximal suffix, stored as `ms + 1` from the
/// Crochemore-Perrin formulation so the scan never needs signed arithmetic.
fn maximalSuffix(
    needle: []const u8,
    comptime direction: Direction,
    comptime order: Order,
) Factor {
    var base: usize = 0;
    var j: usize = 0;
    var k: usize = 1;
    var period: usize = 1;
    while (j + k < needle.len) {
        const a = viewByte(needle, direction, j + k);
        const b = viewByte(needle, direction, base + k - 1);
        if (a == b) {
            if (k == period) {
                j += period;
                k = 1;
            } else {
                k += 1;
            }
            continue;
        }
        const a_precedes = switch (order) {
            .ascending => a < b,
            .descending => a > b,
        };
        if (a_precedes) {
            j += k;
            k = 1;
            period = j + 1 - base;
        } else {
            base = j + 1;
            j = base;
            k = 1;
            period = 1;
        }
    }
    return .{ .crit = base, .period = period };
}

/// Whether the left half of `needle` equals the right half shifted by
/// `period`, the short-period condition of Two-Way.
fn matchesShiftedPrefix(
    needle: []const u8,
    comptime direction: Direction,
    crit: usize,
    period: usize,
) bool {
    var i: usize = 0;
    while (i < crit) : (i += 1) {
        if (viewByte(needle, direction, i) != viewByte(needle, direction, period + i)) {
            return false;
        }
    }
    return true;
}

/// The critical factorization of `needle`, from the maximal suffix under both
/// orders. The later of the two suffixes is the critical position.
///
/// The exact period is kept when the left half matches the right half shifted
/// by that period: the short-period search then reuses both halves. Otherwise
/// the search takes the long-period branch, with a shift larger than either
/// half, so a failed left comparison cannot be repeated on every position.
fn factorize(needle: []const u8, comptime direction: Direction) Factor {
    assert(needle.len > 1);
    const first = maximalSuffix(needle, direction, .ascending);
    const second = maximalSuffix(needle, direction, .descending);
    const chosen = if (first.crit >= second.crit) first else second;
    assert(chosen.period <= needle.len - chosen.crit);
    if (matchesShiftedPrefix(needle, direction, chosen.crit, chosen.period)) {
        return chosen;
    }
    return .{
        .crit = chosen.crit,
        .period = @max(chosen.crit, needle.len - chosen.crit) + 1,
    };
}

/// The candidate at or after `start` whose anchor byte matches.
///
/// A match at `candidate` requires the right part to start with the anchor
/// byte, so every skipped position is impossible. The backward form maps the
/// reversed search coordinate back to the original haystack.
fn nextCandidate(
    comptime direction: Direction,
    haystack: []const u8,
    needle_len: usize,
    crit: usize,
    anchor: u8,
    start: usize,
) ?usize {
    const n = haystack.len;
    return switch (direction) {
        .forward => blk: {
            const from = start + crit;
            const to = n - needle_len + crit;
            const offset = findByte(haystack[from .. to + 1], anchor) orelse break :blk null;
            break :blk from + offset - crit;
        },
        .backward => blk: {
            const low = needle_len - 1 - crit;
            const high = n - 1 - start - crit;
            const offset = findByteBackward(haystack[low .. high + 1], anchor) orelse
                break :blk null;
            const original = low + offset;
            break :blk n - 1 - crit - original;
        },
    };
}

const ComparisonCounter = struct {
    count: usize,

    inline fn tick(self: *ComparisonCounter) void {
        self.count += 1;
    }
};

const NoComparisonCounter = struct {
    inline fn tick(_: *NoComparisonCounter) void {}
};

/// Search `haystack` for `needle` with the canonical Two-Way algorithm.
///
/// The short-period branch keeps `memory`, the index before which the right
/// half was already matched by the previous window, and reuses it for both
/// halves. The long-period branch shifts by more than either half on a left
/// mismatch, so the rechecked left half costs less than the shift. A right
/// mismatch shifts by the matched right run plus one. Every iteration pays
/// its comparisons with new haystack positions, so the total is linear.
fn search(
    comptime direction: Direction,
    haystack: []const u8,
    needle: []const u8,
    crit: usize,
    period: usize,
) ?usize {
    var counter: NoComparisonCounter = .{};
    return searchCounted(direction, NoComparisonCounter, haystack, needle, crit, period, &counter);
}

fn searchCounted(
    comptime direction: Direction,
    comptime Counter: type,
    haystack: []const u8,
    needle: []const u8,
    crit: usize,
    period: usize,
    counter: *Counter,
) ?usize {
    const n = haystack.len;
    const m = needle.len;
    const max_start = n - m;
    const strategy: Strategy = if (period <= m - crit) .short_period else .long_period;
    const anchor = viewByte(needle, direction, crit);
    var start: usize = 0;
    var memory: usize = 0;
    while (start <= max_start) {
        if (memory == 0) {
            start = nextCandidate(direction, haystack, m, crit, anchor, start) orelse return null;
        }
        const right_start = switch (strategy) {
            .short_period => @max(crit, memory),
            .long_period => crit,
        };
        var j = right_start;
        while (j < m) : (j += 1) {
            counter.tick();
            if (viewByte(needle, direction, j) !=
                viewByte(haystack, direction, start + j)) break;
        }
        if (j < m) {
            start += j - crit + 1;
            memory = 0;
            continue;
        }
        const left_start = switch (strategy) {
            .short_period => memory,
            .long_period => 0,
        };
        const left_matches = blk: {
            if (left_start >= crit) break :blk true;
            var i = crit;
            while (i > left_start) {
                i -= 1;
                counter.tick();
                if (viewByte(needle, direction, i) !=
                    viewByte(haystack, direction, start + i)) break :blk false;
            }
            break :blk true;
        };
        if (left_matches) {
            return switch (direction) {
                .forward => start,
                .backward => n - m - start,
            };
        }
        start += period;
        memory = switch (strategy) {
            .short_period => m - period,
            .long_period => 0,
        };
    }
    return null;
}

/// First `byte` in `haystack`.
fn findByte(haystack: []const u8, byte: u8) ?usize {
    return mem.findScalar(u8, haystack, byte);
}

/// Last `byte` in `haystack`.
fn findByteBackward(haystack: []const u8, byte: u8) ?usize {
    return scans.findScalarLast(u8, haystack, byte);
}

fn naiveFind(haystack: []const u8, needle: []const u8) ?usize {
    if (needle.len == 0) return 0;
    if (needle.len > haystack.len) return null;
    var i: usize = 0;
    while (i <= haystack.len - needle.len) : (i += 1) {
        if (mem.eql(u8, haystack[i..][0..needle.len], needle)) return i;
    }
    return null;
}

fn naiveRfind(haystack: []const u8, needle: []const u8) ?usize {
    if (needle.len == 0) return haystack.len;
    if (needle.len > haystack.len) return null;
    var i = haystack.len - needle.len + 1;
    while (i > 0) {
        i -= 1;
        if (mem.eql(u8, haystack[i..][0..needle.len], needle)) return i;
    }
    return null;
}

fn expectFindMatches(haystack: []const u8, needle: []const u8) !void {
    const expected = naiveFind(haystack, needle);
    try testing.expectEqual(expected, find(haystack, needle));
    try testing.expectEqual(expected, Finder.init(needle).find(haystack));
    try testing.expectEqual(expected, mem.find(u8, haystack, needle));
}

fn expectRfindMatches(haystack: []const u8, needle: []const u8) !void {
    const expected = naiveRfind(haystack, needle);
    try testing.expectEqual(expected, rfind(haystack, needle));
    try testing.expectEqual(expected, mem.findLast(u8, haystack, needle));
}

/// Every binary haystack up to `haystack_max` bytes and every binary needle
/// up to `needle_max` bytes, against the naive oracle and std.
fn expectExhaustive(comptime haystack_max: usize, comptime needle_max: usize) !void {
    var hay: [haystack_max]u8 = undefined;
    var needle_buf: [needle_max]u8 = undefined;
    for (0..haystack_max + 1) |hay_len| {
        const hay_count = @as(usize, 1) << @intCast(hay_len);
        var hay_mask: usize = 0;
        while (hay_mask < hay_count) : (hay_mask += 1) {
            for (hay[0..hay_len], 0..) |*byte, bit| {
                byte.* = @intCast((hay_mask >> @intCast(bit)) & 1);
            }
            for (0..needle_max + 1) |needle_len| {
                const needle_count = @as(usize, 1) << @intCast(needle_len);
                var needle_mask: usize = 0;
                while (needle_mask < needle_count) : (needle_mask += 1) {
                    for (needle_buf[0..needle_len], 0..) |*byte, bit| {
                        byte.* = @intCast((needle_mask >> @intCast(bit)) & 1);
                    }
                    try expectFindMatches(hay[0..hay_len], needle_buf[0..needle_len]);
                    try expectRfindMatches(hay[0..hay_len], needle_buf[0..needle_len]);
                }
            }
        }
    }
}

/// Every placement of a set of needles across every length through 80 bytes,
/// then an all-zero haystack with the needle absent. The lengths cover the
/// 16-, 32-, and 64-byte scan boundaries and their scalar tails without
/// deriving the expected index from any block size.
fn expectPlacements() !void {
    const needles = [_][]const u8{
        "a",
        "ab",
        "aba",
        "abab",
        "abcde",
        "abababa",
        "0123456789abcdef",
    };
    var hay: [80]u8 = undefined;
    for (1..hay.len + 1) |hay_len| {
        for (needles) |needle| {
            if (needle.len > hay_len) continue;
            var pos: usize = 0;
            while (pos <= hay_len - needle.len) : (pos += 1) {
                @memset(hay[0..hay_len], 0);
                @memcpy(hay[pos..][0..needle.len], needle);
                try expectFindMatches(hay[0..hay_len], needle);
                try expectRfindMatches(hay[0..hay_len], needle);
            }
            @memset(hay[0..hay_len], 0);
            try expectFindMatches(hay[0..hay_len], needle);
            try expectRfindMatches(hay[0..hay_len], needle);
        }
    }
}

/// Periodic and near-match inputs that defeat skip-table searches.
fn expectAdverse() !void {
    var run: [1024]u8 = undefined;
    @memset(&run, 'a');
    const run_needle = "aaaaaaaaaaaaaaab";
    try testing.expectEqual(@as(?usize, null), find(run[0..], run_needle));
    try testing.expectEqual(@as(?usize, null), rfind(run[0..], run_needle));
    try expectFindMatches(run[0..], run_needle);
    try expectRfindMatches(run[0..], run_needle);

    const repeated = "aaaaaaaaaaaaaaa";
    try testing.expectEqual(@as(?usize, 0), find(run[0..], repeated));
    try testing.expectEqual(@as(?usize, run.len - repeated.len), rfind(run[0..], repeated));

    var shifted: [1024]u8 = undefined;
    shifted[0] = 'c';
    @memset(shifted[1..], 'a');
    const mixed = "baaaaa";
    try testing.expectEqual(@as(?usize, null), find(shifted[0..], mixed));
    try expectFindMatches(shifted[0..], mixed);

    var alternating: [1024]u8 = undefined;
    for (&alternating, 0..) |*byte, index| {
        byte.* = if (index % 2 == 0) 'a' else 'b';
    }
    const periodic = "abababababababab";
    try expectFindMatches(alternating[0 .. alternating.len - 17], periodic);
    try expectRfindMatches(alternating[0 .. alternating.len - 17], periodic);

    var almost: [1024]u8 = undefined;
    @memset(&almost, 'a');
    almost[almost.len - 1] = 'b';
    const prefix = "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa";
    try expectFindMatches(almost[0..], prefix);
    try expectRfindMatches(almost[0..], prefix);
}

fn countComparisons(
    comptime direction: Direction,
    haystack: []const u8,
    needle: []const u8,
) usize {
    const factor = factorize(needle, direction);
    var counter: ComparisonCounter = .{ .count = 0 };
    _ = searchCounted(
        direction,
        ComparisonCounter,
        haystack,
        needle,
        factor.crit,
        factor.period,
        &counter,
    );
    return counter.count;
}

fn expectLinearComparisons(haystack: []const u8, needle: []const u8) !void {
    const limit = 4 * (haystack.len + needle.len) + 16;
    try testing.expect(countComparisons(.forward, haystack, needle) <= limit);
    try testing.expect(countComparisons(.backward, haystack, needle) <= limit);
}

/// Dense-anchor left mismatches and periodic near matches, with a comparison
/// count that fails if the search rechecks a half on every position.
fn expectAdversarialComparisons() !void {
    var dense: [4096]u8 = undefined;
    @memset(&dense, 'a');
    const dense_needle = "baaaaaaaaaaaaaaa";
    try testing.expectEqual(@as(?usize, null), find(dense[0..], dense_needle));
    try testing.expectEqual(@as(?usize, null), rfind(dense[0..], dense_needle));
    try expectLinearComparisons(dense[0..], dense_needle);

    var periodic: [4096]u8 = undefined;
    const periodic_block = "abababababababac";
    for (&periodic, 0..) |*byte, index| {
        byte.* = periodic_block[index % periodic_block.len];
    }
    const periodic_needle = "abababababababab";
    try testing.expectEqual(@as(?usize, null), find(periodic[0..], periodic_needle));
    try testing.expectEqual(@as(?usize, null), rfind(periodic[0..], periodic_needle));
    try expectLinearComparisons(periodic[0..], periodic_needle);

    var left: [4096]u8 = undefined;
    const left_block = "aaaaaaaaaaaaaab";
    for (&left, 0..) |*byte, index| {
        byte.* = left_block[index % left_block.len];
    }
    const left_needle = "aaaaaaaaaaaaaaab";
    try testing.expectEqual(@as(?usize, null), find(left[0..], left_needle));
    try testing.expectEqual(@as(?usize, null), rfind(left[0..], left_needle));
    try expectLinearComparisons(left[0..], left_needle);
}

fn expectRandom(seed: u64, iterations: usize) !void {
    var prng: std.Random.DefaultPrng = .init(seed);
    const random = prng.random();
    var hay: [320]u8 = undefined;
    var needle_buf: [48]u8 = undefined;
    for (0..iterations) |iteration| {
        const hay_len = random.intRangeAtMost(usize, 0, hay.len);
        const needle_len = random.intRangeAtMost(usize, 0, needle_buf.len);
        switch (iteration % 3) {
            0 => for (hay[0..hay_len]) |*byte| {
                byte.* = random.uintLessThan(u8, 2);
            },
            1 => for (hay[0..hay_len]) |*byte| {
                byte.* = random.uintLessThan(u8, 5);
            },
            else => random.bytes(hay[0..hay_len]),
        }
        switch (iteration % 3) {
            0 => for (needle_buf[0..needle_len]) |*byte| {
                byte.* = random.uintLessThan(u8, 2);
            },
            1 => for (needle_buf[0..needle_len]) |*byte| {
                byte.* = random.uintLessThan(u8, 5);
            },
            else => random.bytes(needle_buf[0..needle_len]),
        }
        try expectFindMatches(hay[0..hay_len], needle_buf[0..needle_len]);
        try expectRfindMatches(hay[0..hay_len], needle_buf[0..needle_len]);
    }
}

test find {
    try testing.expectEqual(@as(?usize, 0), find("", ""));
    try testing.expectEqual(@as(?usize, 0), find("abc", ""));
    try testing.expectEqual(@as(?usize, null), find("", "a"));
    try testing.expectEqual(@as(?usize, null), find("abc", "abcd"));
    try testing.expectEqual(@as(?usize, 0), find("abc", "abc"));
    try testing.expectEqual(@as(?usize, 1), find("abc", "bc"));
    try testing.expectEqual(@as(?usize, 0), find("ababa", "aba"));
    try testing.expectEqual(@as(?usize, 0), find("ababa", "ab"));
    try testing.expectEqual(@as(?usize, 0), find("\xff\x00\xff\x00", "\xff\x00"));

    try expectExhaustive(8, 5);
    try expectPlacements();
    try expectAdverse();
    try expectAdversarialComparisons();
    try expectRandom(0x5eed_ca11, 2000);
}

test rfind {
    try testing.expectEqual(@as(?usize, 0), rfind("", ""));
    try testing.expectEqual(@as(?usize, 3), rfind("abc", ""));
    try testing.expectEqual(@as(?usize, null), rfind("", "a"));
    try testing.expectEqual(@as(?usize, null), rfind("abc", "abcd"));
    try testing.expectEqual(@as(?usize, 0), rfind("abc", "abc"));
    try testing.expectEqual(@as(?usize, 1), rfind("abc", "bc"));
    try testing.expectEqual(@as(?usize, 2), rfind("ababa", "aba"));
    try testing.expectEqual(@as(?usize, 2), rfind("ababa", "ab"));
    try testing.expectEqual(@as(?usize, 2), rfind("\xff\x00\xff\x00", "\xff\x00"));

    try expectRfindMatches("one two three four two", "two");
    try expectRfindMatches("aaabaaabaaab", "aaab");
    try expectRandom(0x0dd_f00d, 2000);
}

test Finder {
    var needle_buf: [6]u8 = "needle".*;
    const finder: Finder = .init(needle_buf[0..]);
    try testing.expectEqual(@as(?usize, 0), finder.find("needle"));
    try testing.expectEqual(@as(?usize, 4), finder.find("the needle is here"));
    try testing.expectEqual(@as(?usize, null), finder.find("nothing here"));
    try testing.expectEqual(@as(?usize, 4), Finder.init("needle").find("the needle is here"));

    const empty: Finder = .init("");
    try testing.expectEqual(@as(?usize, 0), empty.find(""));
    try testing.expectEqual(@as(?usize, 0), empty.find("anything"));

    // The finder borrows the needle: changing the bytes changes later answers.
    needle_buf[0] = 'N';
    try testing.expectEqual(@as(?usize, null), finder.find("needle"));
    try testing.expectEqual(@as(?usize, 0), finder.find("Needle"));

    const pair: Finder = .init("abab");
    try testing.expectEqual(@as(?usize, 0), pair.find("abab"));
    try testing.expectEqual(@as(?usize, 2), pair.find("xxababyy"));
    try testing.expectEqual(@as(?usize, null), pair.find("baba"));
}
