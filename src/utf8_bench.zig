//! The utf8 module's benchmarks: the ASCII skip, the table path over text
//! where every byte costs a transition, and a validator fed in pieces,
//! against `std.unicode.utf8ValidateSlice`.

const testingx = @import("testingx");

const std = @import("std");
const stdx = @import("stdx");
const utf8 = stdx.utf8;

const len = 1 << 16;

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
    var validator: utf8.Validator = .init;
    defer b.keepAlive(&validator);
    while (try b.loop()) {
        const hidden = b.blackBox(wide_text[0..len]);
        validator = .init;
        var i: usize = 0;
        while (i < len) : (i += chunk) {
            const n = @min(chunk, len - i);
            if (validator.feed(hidden[i..][0..n]) != n) break;
        }
        b.keepAlive(validator.done());
    }
}
