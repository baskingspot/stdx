//! UTF-8 validation that carries its state.
//!
//! The validator is a shift-DFA, Orson Peters' encoding of the UTF-8
//! automaton (<https://orlp.net/blog/utf8-dfa/>). One 1 KiB table is indexed
//! by the byte, and a transition is a shift of the 32-bit entry by the state.
//! The state sits in the shift count rather than in the load address, so the
//! table read stays off the loop-carried dependency chain and a byte costs one
//! shift. With ASCII skips in front, that is about 1.8 times the rate of
//! `std.unicode.utf8ValidateSlice` over ASCII and 2.5 times its rate over text
//! with no ASCII in it, on a Neoverse-V3; `src/utf8_bench.zig` carries both rows.
//!
//! Three properties follow, and they are the reason to reach for this module
//! over std's validator. `validUpTo` gives the length of the longest valid
//! prefix in one pass. `partial` gives the bytes of a codepoint the state has
//! consumed. A `State` survives the end of a buffer, so a text frame split
//! across two reads is validated once instead of held until complete.
//!
//! Validation only: no decode, no encode, no replacement character. Unicode
//! transcoding lives in `baskingspot/utf`.

const std = @import("std");
const assert = std.debug.assert;
const testing = std.testing;

/// Absorbs continuation bytes until a lead byte resynchronizes it. The second
/// chain of `scan` starts here, which is what lets the chains overlap by four
/// bytes and stay independent.
const sync: u32 = 16;

/// Transition for every byte, packed so that `entry >> state` is the next
/// state. Bit fields overlap, which is what fits 32 transitions per entry in
/// four bytes instead of the five the state count alone needs.
const table: [256]u32 = .{
    0xcae2bb8a, 0xcae2bb8a, 0xcae2bb8a, 0xcae2bb8a, 0xcae2bb8a, 0xcae2bb8a, // 0x00 to 0x7f
    0xcae2bb8a, 0xcae2bb8a, 0xcae2bb8a, 0xcae2bb8a, 0xcae2bb8a, 0xcae2bb8a,
    0xcae2bb8a, 0xcae2bb8a, 0xcae2bb8a, 0xcae2bb8a, 0xcae2bb8a, 0xcae2bb8a,
    0xcae2bb8a, 0xcae2bb8a, 0xcae2bb8a, 0xcae2bb8a, 0xcae2bb8a, 0xcae2bb8a,
    0xcae2bb8a, 0xcae2bb8a, 0xcae2bb8a, 0xcae2bb8a, 0xcae2bb8a, 0xcae2bb8a,
    0xcae2bb8a, 0xcae2bb8a, 0xcae2bb8a, 0xcae2bb8a, 0xcae2bb8a, 0xcae2bb8a,
    0xcae2bb8a, 0xcae2bb8a, 0xcae2bb8a, 0xcae2bb8a, 0xcae2bb8a, 0xcae2bb8a,
    0xcae2bb8a, 0xcae2bb8a, 0xcae2bb8a, 0xcae2bb8a, 0xcae2bb8a, 0xcae2bb8a,
    0xcae2bb8a, 0xcae2bb8a, 0xcae2bb8a, 0xcae2bb8a, 0xcae2bb8a, 0xcae2bb8a,
    0xcae2bb8a, 0xcae2bb8a, 0xcae2bb8a, 0xcae2bb8a, 0xcae2bb8a, 0xcae2bb8a,
    0xcae2bb8a, 0xcae2bb8a, 0xcae2bb8a, 0xcae2bb8a, 0xcae2bb8a, 0xcae2bb8a,
    0xcae2bb8a, 0xcae2bb8a, 0xcae2bb8a, 0xcae2bb8a, 0xcae2bb8a, 0xcae2bb8a,
    0xcae2bb8a, 0xcae2bb8a, 0xcae2bb8a, 0xcae2bb8a, 0xcae2bb8a, 0xcae2bb8a,
    0xcae2bb8a, 0xcae2bb8a, 0xcae2bb8a, 0xcae2bb8a, 0xcae2bb8a, 0xcae2bb8a,
    0xcae2bb8a, 0xcae2bb8a, 0xcae2bb8a, 0xcae2bb8a, 0xcae2bb8a, 0xcae2bb8a,
    0xcae2bb8a, 0xcae2bb8a, 0xcae2bb8a, 0xcae2bb8a, 0xcae2bb8a, 0xcae2bb8a,
    0xcae2bb8a, 0xcae2bb8a, 0xcae2bb8a, 0xcae2bb8a, 0xcae2bb8a, 0xcae2bb8a,
    0xcae2bb8a, 0xcae2bb8a, 0xcae2bb8a, 0xcae2bb8a, 0xcae2bb8a, 0xcae2bb8a,
    0xcae2bb8a, 0xcae2bb8a, 0xcae2bb8a, 0xcae2bb8a, 0xcae2bb8a, 0xcae2bb8a,
    0xcae2bb8a, 0xcae2bb8a, 0xcae2bb8a, 0xcae2bb8a, 0xcae2bb8a, 0xcae2bb8a,
    0xcae2bb8a, 0xcae2bb8a, 0xcae2bb8a, 0xcae2bb8a, 0xcae2bb8a, 0xcae2bb8a,
    0xcae2bb8a, 0xcae2bb8a,
    0xaef05f22, 0xaef05f22, 0xaef05f22, 0xaef05f22, 0xaef05f22, 0xaef05f22, // 0x80 to 0x8f
    0xaef05f22, 0xaef05f22, 0xaef05f22, 0xaef05f22, 0xaef05f22, 0xaef05f22,
    0xaef05f22, 0xaef05f22, 0xaef05f22, 0xaef05f22,
    0xbff05f22, 0xbff05f22, 0xbff05f22, 0xbff05f22, 0xbff05f22, 0xbff05f22, // 0x90 to 0x9f
    0xbff05f22, 0xbff05f22, 0xbff05f22, 0xbff05f22, 0xbff05f22, 0xbff05f22,
    0xbff05f22, 0xbff05f22, 0xbff05f22, 0xbff05f22,
    0xbf905f22, 0xbf905f22, 0xbf905f22, 0xbf905f22, 0xbf905f22, 0xbf905f22, // 0xa0 to 0xbf
    0xbf905f22, 0xbf905f22, 0xbf905f22, 0xbf905f22, 0xbf905f22, 0xbf905f22,
    0xbf905f22, 0xbf905f22, 0xbf905f22, 0xbf905f22, 0xbf905f22, 0xbf905f22,
    0xbf905f22, 0xbf905f22, 0xbf905f22, 0xbf905f22, 0xbf905f22, 0xbf905f22,
    0xbf905f22, 0xbf905f22, 0xbf905f22, 0xbf905f22, 0xbf905f22, 0xbf905f22,
    0xbf905f22, 0xbf905f22,
    0xc6318cbb, 0xc6318cbb, // 0xc0 to 0xc1
    0xcb8dc637, 0xcb8dc637, 0xcb8dc637, 0xcb8dc637, 0xcb8dc637, 0xcb8dc637, // 0xc2 to 0xdf
    0xcb8dc637, 0xcb8dc637, 0xcb8dc637, 0xcb8dc637, 0xcb8dc637, 0xcb8dc637,
    0xcb8dc637, 0xcb8dc637, 0xcb8dc637, 0xcb8dc637, 0xcb8dc637, 0xcb8dc637,
    0xcb8dc637, 0xcb8dc637, 0xcb8dc637, 0xcb8dc637, 0xcb8dc637, 0xcb8dc637,
    0xcb8dc637, 0xcb8dc637, 0xcb8dc637, 0xcb8dc637, 0xcb8dc637, 0xcb8dc637,
    0xc6565dd9, // 0xe0
    0xc8c7771d, 0xc8c7771d, 0xc8c7771d, 0xc8c7771d, 0xc8c7771d, 0xc8c7771d, // 0xe1 to 0xec
    0xc8c7771d, 0xc8c7771d, 0xc8c7771d, 0xc8c7771d, 0xc8c7771d, 0xc8c7771d,
    0xc63318cc, // 0xed
    0xc8c7771d, 0xc8c7771d, // 0xee to 0xef
    0xcbbaeeeb, // 0xf0
    0xc8c97725, 0xc8c97725, 0xc8c97725, // 0xf1 to 0xf3
    0xc6546551, // 0xf4
    0xc6318cbb, 0xc6318cbb, 0xc6318cbb, 0xc6318cbb, 0xc6318cbb, 0xc6318cbb, // 0xf5 to 0xff
    0xc6318cbb, 0xc6318cbb, 0xc6318cbb, 0xc6318cbb, 0xc6318cbb,
};

/// Bit `s` is set when state `s` is a real state. The other twenty entries
/// are padding that keeps every transition of an invalid state invalid.
const validity: u32 = 0x4459a285;

/// Bits `(s + 12) mod 32` and up, two per state: how many bytes of a
/// codepoint state `s` has consumed.
const pending: u32 = 0x92283845;

/// A position in a UTF-8 sequence.
///
/// States are canonical, so equality means the same position: `state ==
/// .accept` is exactly "every codepoint fed so far is complete", and
/// `complete` is the question form.
///
/// ```zig
/// var state: utf8.State = .init;
/// for (chunks) |chunk| {
///     if (state.feed(chunk) != chunk.len) return error.InvalidUtf8;
/// }
/// if (!state.complete()) return error.InvalidUtf8;
/// ```
pub const State = enum(u5) {
    /// Every codepoint fed so far is complete.
    accept = 2,
    _,

    /// The state before the first byte.
    pub const init: State = .accept;

    /// The state after `byte`.
    pub fn step(self: State, byte: u8) State {
        return @fromBackingInt(@truncate(table[byte] >> @backingInt(self)));
    }

    /// Feeds `bytes` and returns how many it consumed. A value below
    /// `bytes.len` means a byte does not extend a well-formed sequence, and
    /// puts the state in a failed position that stays failed. A whole buffer
    /// that ends part way through a codepoint returns `bytes.len`; `complete`
    /// reports the difference.
    pub fn feed(self: *State, bytes: []const u8) usize {
        const s = scan(self.*, bytes);
        if (s.at < bytes.len) {
            self.* = failed;
            return restart(s.at, s.state);
        }
        self.* = s.state;
        return bytes.len;
    }

    /// Reports whether every byte fed so far belongs to a well-formed
    /// sequence. False once a sequence has failed, and true for a state that
    /// is part way through a codepoint, which `complete` and `partial` tell
    /// apart.
    pub fn ok(self: State) bool {
        return (validity >> @backingInt(self)) & 1 == 1;
    }

    /// The number of bytes of a codepoint this state has consumed. Zero at a
    /// character boundary.
    pub fn partial(self: State) u2 {
        return @intCast((pending >> (@backingInt(self) +% 12)) & 3);
    }

    /// Reports whether everything fed so far is a whole number of codepoints.
    /// False at a failed state, and false at a buffer boundary that split
    /// one.
    pub fn complete(self: State) bool {
        return self == .accept;
    }
};

/// The state a failed validation holds. Every transition out of an invalid
/// state is invalid, so a failed state stays failed.
const failed: State = @fromBackingInt(1);

/// The length of the longest prefix of `bytes` that is well-formed UTF-8. A
/// trailing partial codepoint is not counted, so this is the offset of the
/// first byte of the first ill-formed sequence, and `bytes.len` when the
/// whole buffer is valid.
pub fn validUpTo(bytes: []const u8) usize {
    const s = scan(.init, bytes);
    return restart(s.at, s.state);
}

/// Reports whether `bytes` is well-formed UTF-8.
pub fn validate(bytes: []const u8) bool {
    if (bytes.len >= 8 and bytes.len <= 32 and isAscii(bytes)) return true;
    return validUpTo(bytes) == bytes.len;
}

/// Where a scan stopped, and the state it stopped in.
const Scan = struct {
    /// The index of the byte that stopped the scan, or `bytes.len`.
    at: usize,
    /// The state before that byte, or after the last byte when `at` is the
    /// end.
    state: State,
};

/// The offset of the ill-formed sequence a scan stopped at. Bytes of a
/// codepoint that the scan consumed but did not finish are not valid on their
/// own, so they come off the count.
fn restart(at: usize, state: State) usize {
    return at - @min(@as(usize, state.partial()), at);
}

fn scan(state: State, bytes: []const u8) Scan {
    var s: u32 = @backingInt(state);
    var i: usize = 0;
    while (i + 32 <= bytes.len) : (i += 32) {
        // A chunk of ASCII needs no table, and a chunk that starts at a
        // character boundary ends at one, so the whole 32 bytes can be
        // skipped.
        if (s == @backingInt(State.accept) and isAscii(bytes[i..][0..32])) continue;
        // Two chains over the chunk, the second starting from `sync` on the
        // last four bytes of the first. Four bytes is the longest codepoint,
        // so the overlap always lands on a boundary the second chain can
        // resynchronize from, and the two chains interleave in the pipeline.
        var a = s;
        var b: u32 = sync;
        var j: usize = 0;
        while (j < 18) : (j += 1) {
            a = rawStep(a, bytes[i + j]);
            b = rawStep(b, bytes[i + j + 14]);
        }
        if (!rawOk(a) or !rawOk(b)) break;
        s = b & 31;
    }
    // Short buffers and the tail of a long one: a 16-byte check, then a
    // byte-at-a-time high-bit scan, so ASCII never pays for the table.
    if (s == @backingInt(State.accept)) {
        if (i + 16 <= bytes.len and isAscii(bytes[i..][0..16])) i += 16;
        while (i < bytes.len and bytes[i] & 0x80 == 0) : (i += 1) {}
    }
    while (i < bytes.len) : (i += 1) {
        const next = rawStep(s, bytes[i]);
        if (!rawOk(next)) break;
        s = next & 31;
    }
    return .{ .at = i, .state = @fromBackingInt(@intCast(s)) };
}

/// The transition with the state left unpacked, so the loops avoid a mask per
/// byte. Narrowing to the shift operand's width is free: both aarch64 and
/// x86-64 shift by the count modulo the register width.
inline fn rawStep(state: u32, byte: u8) u32 {
    return table[byte] >> @as(u5, @truncate(state));
}

inline fn rawOk(state: u32) bool {
    return (validity >> @as(u5, @truncate(state))) & 1 == 1;
}

// At 16 to 32 bytes the first and last 16 bytes overlap or touch.
// Below 16 bytes the two inner reads repeat the last and first words.
inline fn isAscii(bytes: []const u8) bool {
    assert(bytes.len >= 8);
    assert(bytes.len <= 32);
    const last = bytes.len - 8;
    const offsets = [_]usize{ 0, @min(last, 8), last -| 8, last };
    var acc: u64 = 0;
    inline for (offsets) |i| acc |= std.mem.readInt(u64, bytes[i..][0..8], .little);
    return acc & 0x8080_8080_8080_8080 == 0;
}

test "step" {
    try testing.expectEqual(State.accept, State.init.step('a'));
    try testing.expectEqual(State.accept, State.init.step(0x7F));
    // A continuation byte with nothing before it.
    try testing.expect(!State.init.step(0x80).ok());
    // A lead byte of a two-byte sequence, then its continuation.
    const lead = State.init.step(0xC3);
    try testing.expect(lead.ok());
    try testing.expectEqual(1, lead.partial());
    const whole = lead.step(0xA9);
    try testing.expect(whole.ok());
    try testing.expectEqual(State.accept, whole);
    try testing.expectEqual(0, whole.partial());
}

test "the four ways to be ill-formed" {
    // A lone continuation byte, overlong forms, surrogates, a value above
    // U+10FFFF, and bytes that cannot lead a sequence.
    const cases = [_][]const u8{
        "\x80",
        "\xC0\x80",
        "\xC1\xBF",
        "\xE0\x80\x80",
        "\xED\xA0\x80",
        "\xED\xBF\xBF",
        "\xF4\x90\x80\x80",
        "\xF5\x80\x80\x80",
        "\xFE",
        "\xFF",
    };
    for (cases) |case| {
        var s: State = .init;
        for (case) |b| s = s.step(b);
        try testing.expect(!s.ok());
        try testing.expect(!validate(case));
    }
}

test "validUpTo" {
    const cases = [_]struct { bytes: []const u8, want: usize }{
        .{ .bytes = "", .want = 0 },
        .{ .bytes = "abc", .want = 3 },
        .{ .bytes = "\xC2\xA9", .want = 2 },
        .{ .bytes = "a\xC2\xA9b", .want = 4 },
        // A partial codepoint at the end is not valid on its own.
        .{ .bytes = "\xE4", .want = 0 },
        .{ .bytes = "\xE4\xB8", .want = 0 },
        .{ .bytes = "a\xE4\xB8", .want = 1 },
        // The error is at byte 4, and the valid prefix stops at 1.
        .{ .bytes = "a\xE4\xB8x", .want = 1 },
        .{ .bytes = "abc\xDF\x64", .want = 3 },
        .{ .bytes = "\xC0\x80", .want = 0 },
        .{ .bytes = "\xED\xA0\x80", .want = 0 },
        .{ .bytes = "\xF4\x90\x80\x80", .want = 0 },
        .{ .bytes = "hello \xF0\x9F\xA6\x8E", .want = 10 },
    };
    for (cases) |case| {
        try testing.expectEqual(case.want, validUpTo(case.bytes));
    }
}

test validate {
    try testing.expect(validate(""));
    try testing.expect(validate("The quick brown fox."));
    try testing.expect(validate("caf\xC3\xA9"));
    try testing.expect(validate("\xF0\x9F\xA6\x8E"));
    try testing.expect(!validate("\xE4\xB8"));
    try testing.expect(!validate("a\x80b"));
}

test "the boundary between the chunk loop and the tail loop" {
    // Every length up to a few chunks, for text whose codepoints do not
    // divide 32: the tail runs from a state the chunk loop left partway
    // through a codepoint.
    const pattern = "\xC3\xA9\xE4\xB8\xAD\xF0\x9F\xA6\x8E";
    var buf: [256]u8 = undefined;
    for (0..buf.len + 1) |len| {
        for (0..len) |k| buf[k] = pattern[k % pattern.len];
        const slice = buf[0..len];
        try testing.expectEqual(bruteMax(slice), validUpTo(slice));
    }
}

test "the ASCII skip agrees with the table path" {
    // 64 bytes of ASCII in front of each case, so the skip fires on two
    // chunks, then every shape of non-ASCII and of error.
    const tails = [_][]const u8{
        "",
        "a",
        "\xC2\xA9",
        "\xE4\xB8\xAD",
        "\xF0\x9F\xA6\x8E",
        "\x80",
        "\xE4",
        "\xE4\xB8",
        "\xF5",
        "\xC0\x80",
    };
    var buf: [96]u8 = undefined;
    @memset(buf[0..64], 'a');
    for (tails) |tail| {
        @memcpy(buf[64..][0..tail.len], tail);
        const slice = buf[0 .. 64 + tail.len];
        try testing.expectEqual(bruteMax(slice), validUpTo(slice));
        try testing.expectEqual(bruteMax(slice) == slice.len, validate(slice));
    }
}

test "short ASCII with one valid or invalid sequence at every offset" {
    const sequences = [_][]const u8{
        "\x80",   "\xC0\x80", "\xE4\xB8",  "\xED\xA0\x80", "\xF4\x90\x80\x80",
        "\u{e9}", "\u{4e2d}", "\u{1f98e}",
    };
    var buf: [64]u8 = @splat('a');
    for (0..buf.len + 1) |len| {
        // Vary the start alignment and leave no padding after the slice.
        const bytes = buf[buf.len - len ..];
        try testing.expect(validate(bytes));
        try testing.expectEqual(len, validUpTo(bytes));
        for (sequences) |seq| {
            if (seq.len > len) continue;
            for (0..len - seq.len + 1) |pos| {
                const span = bytes[pos..][0..seq.len];
                @memcpy(span, seq);
                const valid = std.unicode.utf8ValidateSlice(bytes);
                try testing.expectEqual(valid, validate(bytes));
                try testing.expectEqual(if (valid) len else pos, validUpTo(bytes));
                @memset(span, 'a');
            }
        }
    }
}

test "one state across a split codepoint" {
    const text = "hello \xE4\xB8\xAD\xF0\x9F\xA6\x8E world";
    // Every split point, including ones inside a codepoint.
    for (0..text.len + 1) |cut| {
        var state: State = .init;
        try testing.expectEqual(cut, state.feed(text[0..cut]));
        try testing.expectEqual(text.len - cut, state.feed(text[cut..]));
        try testing.expect(state.complete());
    }
    // One byte at a time.
    var state: State = .init;
    for (text) |b| try testing.expectEqual(1, state.feed(&.{b}));
    try testing.expect(state.complete());
}

test "a failure sticks" {
    var state: State = .init;
    // Every byte is consumed: `E4 B8` is a valid start of a three-byte
    // sequence, so the state is part way through one, not failed.
    try testing.expectEqual(5, state.feed("abc\xE4\xB8"));
    try testing.expect(!state.complete());
    try testing.expectEqual(0, state.feed("x"));
    try testing.expect(!state.complete());
    try testing.expectEqual(0, state.feed("more text"));
    try testing.expectEqual(0, state.feed(""));
    try testing.expect(!state.complete());
}

test "a buffer that ends inside a codepoint is not complete" {
    var state: State = .init;
    try testing.expectEqual(2, state.feed("\xE4\xB8"));
    try testing.expect(state.ok());
    try testing.expect(!state.complete());
    try testing.expectEqual(2, state.partial());
    try testing.expectEqual(1, state.feed("\xAD"));
    try testing.expect(state.complete());
}

test "the failed state absorbs every byte" {
    for (0..256) |b| {
        try testing.expect(!failed.step(@intCast(b)).ok());
    }
}

test "agrees with the standard library" {
    var prng: std.Random.DefaultPrng = .init(0x5EED);
    const random = prng.random();
    var buf: [192]u8 = undefined;
    const alphabet = [_]u8{
        0x00, 0x41, 0x7F, 0x80, 0x8F, 0x90, 0x9F, 0xA0, 0xBF,
        0xC0, 0xC1, 0xC2, 0xDF, 0xE0, 0xED, 0xEF, 0xF0, 0xF4,
        0xF5, 0xFF,
    };
    for (0..20_000) |_| {
        const len = random.intRangeAtMost(usize, 0, buf.len);
        const bytes = buf[0..len];
        switch (random.uintLessThan(u8, 3)) {
            // Bytes that matter, so failures are dense.
            0 => for (bytes) |*b| {
                b.* = alphabet[random.uintLessThan(usize, alphabet.len)];
            },
            // An ASCII suffix fills any space after the last whole codepoint.
            1 => {
                @memset(bytes, 'a');
                var k: usize = 0;
                while (k < len) {
                    var encoded: [4]u8 = undefined;
                    const n = std.unicode.utf8Encode(
                        random.intRangeAtMost(u21, 0, 0x10FFFF),
                        &encoded,
                    ) catch break;
                    if (k + n > len) break;
                    @memcpy(bytes[k..][0..n], encoded[0..n]);
                    k += n;
                }
            },
            // Anything at all.
            else => random.bytes(bytes),
        }
        const want = bruteMax(bytes);
        try testing.expectEqual(want, validUpTo(bytes));
        try testing.expectEqual(want == len, validate(bytes));

        // `step` byte by byte must end where the buffer forms end: a failed
        // step at or after the last valid byte, and otherwise a state whose
        // pending bytes are exactly what the prefix leaves off.
        var state: State = .init;
        var failed_at: ?usize = null;
        for (bytes, 0..) |b, k| {
            const next = state.step(b);
            if (!next.ok()) {
                failed_at = k;
                break;
            }
            state = next;
        }
        if (failed_at) |k| {
            try testing.expect(want <= k);
        } else {
            try testing.expectEqual(want + @as(usize, state.partial()), len);
        }

        // `feed` in two pieces agrees with the whole-buffer answer. A buffer
        // that only ends part way through a codepoint consumes all of both
        // pieces, so the completeness check is what settles it.
        var fed: State = .init;
        const half = len / 2;
        const first = fed.feed(bytes[0..half]);
        const second = fed.feed(bytes[half..]);
        const whole = first == half and second == len - half and fed.complete();
        try testing.expectEqual(want == len, whole);
    }
}

/// The largest prefix of `bytes` that std calls well-formed, by trying every
/// length.
fn bruteMax(bytes: []const u8) usize {
    var best: usize = 0;
    var q: usize = 0;
    while (q <= bytes.len) : (q += 1) {
        if (std.unicode.utf8ValidateSlice(bytes[0..q])) best = q;
    }
    return best;
}
