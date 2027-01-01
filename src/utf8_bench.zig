//! The utf8 module's benchmarks: the ASCII skip, the table path over text
//! where every byte costs a transition, and a validator fed in pieces,
//! against `std.unicode.utf8ValidateSlice`.

const std = @import("std");

const stdx = @import("stdx");
const utf8 = stdx.utf8;
const testingx = @import("testingx");

const len = 1 << 16;
const short_12 = 12;
const short_20 = 20;

var ascii_text: [len]u8 = undefined;
var wide_text: [len]u8 = undefined;
var filled = false;

/// Two-, three-, and four-byte codepoints, so no run of the pattern is ASCII
/// and the skip never fires.
const wide_pattern = "\u{07ff}\u{4e2d}\u{1f600}";

fn fill() void {
    if (filled) return;
    @memset(&ascii_text, 'a');
    var k: usize = 0;
    while (k + wide_pattern.len <= len) {
        @memcpy(wide_text[k..][0..wide_pattern.len], wide_pattern);
        k += wide_pattern.len;
    }
    // A whole codepoint in the tail keeps the buffer valid.
    @memcpy(wide_text[k..][0..3], "\u{4e2d}");
    k += 3;
    @memset(wide_text[k..], 'a');
    filled = true;
}

pub fn benchmarkAscii(b: *testingx.B) !void {
    fill();
    var sink: usize = 0;
    defer b.keepAlive(sink);
    while (try b.loop()) {
        const hidden = b.blackBox(ascii_text[0..len]);
        sink +%= utf8.validUpTo(hidden);
    }
}

pub fn benchmarkAsciiStd(b: *testingx.B) !void {
    fill();
    var sink: usize = 0;
    defer b.keepAlive(sink);
    while (try b.loop()) {
        const hidden = b.blackBox(ascii_text[0..len]);
        sink +%= @intFromBool(std.unicode.utf8ValidateSlice(hidden));
    }
}

/// A 12-byte ASCII field: the scalar high-bit scan, with no vector chunk.
pub fn benchmarkAsciiShort12(b: *testingx.B) !void {
    fill();
    var sink: usize = 0;
    defer b.keepAlive(sink);
    while (try b.loop()) {
        const hidden = b.blackBox(ascii_text[0..short_12]);
        sink +%= utf8.validUpTo(hidden);
    }
}

pub fn benchmarkAsciiShort12Std(b: *testingx.B) !void {
    fill();
    var sink: usize = 0;
    defer b.keepAlive(sink);
    while (try b.loop()) {
        const hidden = b.blackBox(ascii_text[0..short_12]);
        sink +%= @intFromBool(std.unicode.utf8ValidateSlice(hidden));
    }
}

/// A 20-byte ASCII field: one 16-byte check, then the scalar scan.
pub fn benchmarkAsciiShort20(b: *testingx.B) !void {
    fill();
    var sink: usize = 0;
    defer b.keepAlive(sink);
    while (try b.loop()) {
        const hidden = b.blackBox(ascii_text[0..short_20]);
        sink +%= utf8.validUpTo(hidden);
    }
}

pub fn benchmarkAsciiShort20Std(b: *testingx.B) !void {
    fill();
    var sink: usize = 0;
    defer b.keepAlive(sink);
    while (try b.loop()) {
        const hidden = b.blackBox(ascii_text[0..short_20]);
        sink +%= @intFromBool(std.unicode.utf8ValidateSlice(hidden));
    }
}

pub fn benchmarkValidateShortAscii(b: *testingx.B) !void {
    return validateShort(b, "");
}

pub fn benchmarkValidateShortMixed(b: *testingx.B) !void {
    return validateShort(b, "\u{4e2d}");
}

pub fn benchmarkValidateShortInvalid(b: *testingx.B) !void {
    return validateShort(b, "\xE4\xB8");
}

// One batch of 4096 fields per iteration. The same printable ASCII fields
// end in a complete or truncated codepoint for the two fallback cases.
fn validateShort(b: *testingx.B, comptime suffix: []const u8) !void {
    var prng: std.Random.DefaultPrng = .init(0x5eed);
    const random = prng.random();
    var fields: [4096][]const u8 = undefined;
    var storage: [fields.len * 30]u8 = undefined;
    var used: usize = 0;
    for (&fields) |*field| {
        const size = random.intRangeAtMost(u8, 12, 30);
        const bytes = storage[used..][0..size];
        for (bytes) |*byte| byte.* = random.intRangeAtMost(u8, ' ', '~');
        @memcpy(bytes[size - suffix.len ..], suffix);
        field.* = bytes;
        used += size;
    }

    var sink: usize = 0;
    defer b.keepAlive(sink);
    while (try b.loop()) {
        for (b.blackBox(&fields)) |field| sink +%= @intFromBool(utf8.validate(field));
    }
}

pub fn benchmarkWide(b: *testingx.B) !void {
    fill();
    var sink: usize = 0;
    defer b.keepAlive(sink);
    while (try b.loop()) {
        const hidden = b.blackBox(wide_text[0..len]);
        sink +%= utf8.validUpTo(hidden);
    }
}

pub fn benchmarkWideStd(b: *testingx.B) !void {
    fill();
    var sink: usize = 0;
    defer b.keepAlive(sink);
    while (try b.loop()) {
        const hidden = b.blackBox(wide_text[0..len]);
        sink +%= @intFromBool(std.unicode.utf8ValidateSlice(hidden));
    }
}

/// One validator carried across the whole buffer in 4 KiB pieces, which is
/// what a text frame arriving in reads does.
pub fn benchmarkWideChunks(b: *testingx.B) !void {
    const chunk = 1 << 12;
    fill();
    var state: utf8.State = .init;
    defer b.keepAlive(&state);
    while (try b.loop()) {
        const hidden = b.blackBox(wide_text[0..len]);
        state = .init;
        var i: usize = 0;
        while (i < len) : (i += chunk) {
            const n = @min(chunk, len - i);
            if (state.feed(hidden[i..][0..n]) != n) break;
        }
        b.keepAlive(state.complete());
    }
}
