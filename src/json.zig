//! Single-pass JSON string encoding with UTF-8 replacement and output caps.
//!
//! `std.json.Stringify` validates UTF-8 and scans for escapes in separate
//! passes, encodes invalid UTF-8 byte slices as integer arrays, and has no
//! per-field byte ceiling. These primitives encode any byte slice as a valid
//! JSON string in one pass: plain ASCII spans scan 16 bytes at a time and
//! copy directly into the writer buffer, non-ASCII spans validate in bulk
//! through `utf8.validUpTo`, and ill-formed sequences become `\uFFFD`.
//!
//! `StringWriter` wraps an `*Io.Writer` with the same escaping and UTF-8
//! boundary handling for streaming callers and `{f}` format methods.

const std = @import("std");
const assert = std.debug.assert;
const Io = std.Io;
const math = std.math;
const testing = std.testing;
const unicode = std.unicode;

const utf8 = @import("utf8.zig");

/// Vector width for the ASCII and escape scans, capped at 16 bytes:
/// one native 128-bit register (NEON / SSE) without SVE or 256-bit
/// split-vector latency on short log strings. Null on scalar targets.
const simd_width: ?comptime_int = if (std.simd.suggestVectorLength(u8)) |suggested|
    @min(suggested, 16)
else
    null;

const Chunk = if (simd_width) |width| @Vector(width, u8) else void;

/// Write `bytes` as a quoted JSON string in one pass. Ill-formed UTF-8
/// sequences become `\uFFFD` so the output stays a valid JSON string.
pub fn writeString(w: *Io.Writer, bytes: []const u8) Io.Writer.Error!void {
    return writeStringLimited(w, bytes, math.maxInt(usize));
}

/// Write `bytes` as a quoted JSON string, stopping before the escaped
/// content (excluding the enclosing quotes) exceeds `max_bytes` on a
/// UTF-8 codepoint boundary.
pub fn writeStringLimited(
    w: *Io.Writer,
    bytes: []const u8,
    max_bytes: usize,
) Io.Writer.Error!void {
    if (bytes.len <= max_bytes and w.buffer.len - w.end >= bytes.len + 2) {
        const plain_len = scanPlainAscii(bytes, bytes.len);
        const dst = w.buffer[w.end..];
        dst[0] = '"';
        if (plain_len == bytes.len) {
            @memcpy(dst[1 .. 1 + bytes.len], bytes);
            dst[1 + bytes.len] = '"';
            w.end += bytes.len + 2;
            return;
        }
        return writeStringSlow(w, bytes, plain_len, max_bytes);
    }
    try w.writeByte('"');
    try writeEscapedLimited(w, bytes, max_bytes);
    try w.writeByte('"');
}

fn writeStringSlow(
    w: *Io.Writer,
    bytes: []const u8,
    plain_len: usize,
    max_bytes: usize,
) Io.Writer.Error!void {
    @branchHint(.cold);
    const dst = w.buffer[w.end..];
    // Stopped on a non-ASCII byte (not an ASCII escape): check once
    // whether the remainder is valid UTF-8 with no JSON escapes so
    // mixed ASCII/UTF-8 strings copy in a single memcpy.
    if (bytes[plain_len] >= 0x80) {
        const tail = bytes[plain_len..];
        if (scanNoEscape(tail, tail.len) == tail.len and utf8.validate(tail)) {
            @memcpy(dst[1 .. 1 + bytes.len], bytes);
            dst[1 + bytes.len] = '"';
            w.end += bytes.len + 2;
            return;
        }
    }
    @memcpy(dst[1 .. 1 + plain_len], bytes[0..plain_len]);
    w.end += 1 + plain_len;
    try writeEscapedFrom(w, bytes, plain_len, plain_len, max_bytes);
    try w.writeByte('"');
}

/// Write the escaped JSON body of `bytes` without enclosing quotes.
pub fn writeEscaped(w: *Io.Writer, bytes: []const u8) Io.Writer.Error!void {
    return writeEscapedLimited(w, bytes, math.maxInt(usize));
}

/// Write the escaped JSON body of `bytes` without enclosing quotes,
/// stopping before the emitted length exceeds `max_bytes` on a UTF-8
/// codepoint boundary.
pub fn writeEscapedLimited(
    w: *Io.Writer,
    bytes: []const u8,
    max_bytes: usize,
) Io.Writer.Error!void {
    return writeEscapedFrom(w, bytes, 0, 0, max_bytes);
}

/// Escape `bytes` into a quoted JSON string literal at compile time.
/// Matches `writeString` byte for byte, including `\uFFFD` replacement
/// for invalid UTF-8.
pub fn comptimeString(comptime bytes: []const u8) []const u8 {
    comptime {
        @setEvalBranchQuota(@max(1000, bytes.len * 100));
        var out: []const u8 = "\"";
        var i: usize = 0;
        while (i < bytes.len) {
            const b = bytes[i];
            if (b < 0x80) {
                out = out ++ switch (b) {
                    '"' => "\\\"",
                    '\\' => "\\\\",
                    '\n' => "\\n",
                    '\r' => "\\r",
                    '\t' => "\\t",
                    0x00...0x08, 0x0b, 0x0c, 0x0e...0x1f => std.fmt.comptimePrint(
                        "\\u{x:0>4}",
                        .{b},
                    ),
                    else => &[_]u8{b},
                };
                i += 1;
                continue;
            }
            const seq_len = unicode.utf8ByteSequenceLength(b) catch {
                out = out ++ "\\uFFFD";
                i += 1;
                continue;
            };
            if (i + seq_len > bytes.len or !unicode.utf8ValidateSlice(bytes[i .. i + seq_len])) {
                out = out ++ "\\uFFFD";
                i += 1;
                continue;
            }
            out = out ++ bytes[i .. i + seq_len];
            i += seq_len;
        }
        return out ++ "\"";
    }
}

/// Streaming `Io.Writer` that escapes arbitrary bytes into one quoted
/// JSON string on `out`. Ill-formed UTF-8 becomes `\uFFFD`, and
/// multibyte codepoints split across `drain` calls are reassembled in
/// `pending` before validation.
///
/// The opening quote is deferred until the first `drain` or `finish`,
/// so values that fit in the caller-provided staging `buffer` take the
/// single-shot `writeString` path. Always call `finish` to emit the
/// closing quote and flush any buffered or trailing bytes.
pub const StringWriter = struct {
    out: *Io.Writer,
    writer: Io.Writer,
    pending: [3]u8,
    pending_len: u8,
    opened: bool,

    const vtable: Io.Writer.VTable = .{
        .drain = drain,
        .flush = Io.Writer.noopFlush,
    };

    /// Bind `out` with a caller-owned staging buffer (empty `&.{}` is
    /// valid for unbuffered streaming).
    pub fn init(out: *Io.Writer, buffer: []u8) StringWriter {
        return .{
            .out = out,
            .writer = .{ .buffer = buffer, .vtable = &vtable },
            .pending = undefined,
            .pending_len = 0,
            .opened = false,
        };
    }

    fn drain(w: *Io.Writer, data: []const []const u8, splat: usize) Io.Writer.Error!usize {
        const self: *StringWriter = @fieldParentPtr("writer", w);
        if (!self.opened) {
            try self.out.writeByte('"');
            self.opened = true;
        }
        if (w.end > 0) {
            try self.feed(w.buffer[0..w.end]);
            w.end = 0;
        }
        assert(data.len > 0);
        var consumed: usize = 0;
        for (data[0 .. data.len - 1]) |slice| {
            try self.feed(slice);
            consumed += slice.len;
        }
        const pattern = data[data.len - 1];
        for (0..splat) |_| {
            try self.feed(pattern);
            consumed += pattern.len;
        }
        return consumed;
    }

    /// Flush buffered bytes, replace any incomplete trailing UTF-8
    /// sequence with `\uFFFD`, and write the closing quote.
    pub fn finish(self: *StringWriter) Io.Writer.Error!void {
        if (!self.opened) {
            const buffered = self.writer.buffer[0..self.writer.end];
            self.writer.end = 0;
            try writeString(self.out, buffered);
            return;
        }
        if (self.writer.end > 0) {
            try self.feed(self.writer.buffer[0..self.writer.end]);
            self.writer.end = 0;
        }
        if (self.pending_len > 0) {
            try writeEscaped(self.out, self.pending[0..self.pending_len]);
            self.pending_len = 0;
        }
        try self.out.writeByte('"');
    }

    fn feed(self: *StringWriter, chunk: []const u8) Io.Writer.Error!void {
        var rest = chunk;
        while (self.pending_len > 0 and rest.len > 0) {
            // Join the saved tail with up to 3 bytes from `rest` so any
            // codepoint straddling the chunk boundary completes here.
            var combined: [6]u8 = undefined;
            const p_len: usize = self.pending_len;
            @memcpy(combined[0..p_len], self.pending[0..p_len]);
            const take = @min(3, rest.len);
            @memcpy(combined[p_len .. p_len + take], rest[0..take]);
            self.pending_len = 0;
            rest = rest[take..];

            try self.feedComplete(combined[0 .. p_len + take]);
        }
        if (rest.len > 0) try self.feedComplete(rest);
    }

    fn feedComplete(self: *StringWriter, bytes: []const u8) Io.Writer.Error!void {
        var i: usize = 0;
        while (i < bytes.len) {
            const b = bytes[i];
            if (b < 0x80) {
                if (isPlainAscii(b)) {
                    const span = scanPlainAscii(bytes[i..], bytes.len - i);
                    try self.out.writeAll(bytes[i .. i + span]);
                    i += span;
                    continue;
                }
                try writeAsciiEscape(self.out, b);
                i += 1;
                continue;
            }
            const span_end = i + scanNoEscape(bytes[i..], bytes.len - i);
            const at_end = span_end == bytes.len;
            while (i < span_end) {
                const valid = utf8.validUpTo(bytes[i..span_end]);
                if (valid > 0) {
                    try self.out.writeAll(bytes[i .. i + valid]);
                    i += valid;
                }
                if (i < span_end) {
                    if (at_end) {
                        const seq_len = unicode.utf8ByteSequenceLength(bytes[i]) catch {
                            try self.out.writeAll("\\uFFFD");
                            i += 1;
                            continue;
                        };
                        if (i + seq_len > span_end) {
                            const tail = span_end - i;
                            @memcpy(self.pending[0..tail], bytes[i..span_end]);
                            self.pending_len = @intCast(tail);
                            return;
                        }
                    }
                    try self.out.writeAll("\\uFFFD");
                    i += 1;
                }
            }
        }
    }
};

inline fn isPlainAscii(b: u8) bool {
    return b >= 0x20 and b < 0x80 and b != '"' and b != '\\';
}

inline fn isNoEscape(b: u8) bool {
    return b >= 0x20 and b != '"' and b != '\\';
}

inline fn isPlainAsciiVec(chunk: Chunk) bool {
    const plain = (chunk >= @as(Chunk, @splat(0x20))) &
        (chunk < @as(Chunk, @splat(0x80))) &
        (chunk != @as(Chunk, @splat('"'))) &
        (chunk != @as(Chunk, @splat('\\')));
    return @reduce(.And, plain);
}

inline fn isNoEscapeVec(chunk: Chunk) bool {
    const ok = (chunk >= @as(Chunk, @splat(0x20))) &
        (chunk != @as(Chunk, @splat('"'))) &
        (chunk != @as(Chunk, @splat('\\')));
    return @reduce(.And, ok);
}

inline fn scanPlainAscii(bytes: []const u8, limit_len: usize) usize {
    const n = @min(bytes.len, limit_len);
    var i: usize = 0;
    if (comptime simd_width) |width| {
        while (i + width <= n and isPlainAsciiVec(bytes[i..][0..width].*)) : (i += width) {}
    }
    while (i < n and isPlainAscii(bytes[i])) : (i += 1) {}
    return i;
}

inline fn scanNoEscape(bytes: []const u8, limit_len: usize) usize {
    const n = @min(bytes.len, limit_len);
    var i: usize = 0;
    if (comptime simd_width) |width| {
        while (i + width <= n and isNoEscapeVec(bytes[i..][0..width].*)) : (i += width) {}
    }
    while (i < n and isNoEscape(bytes[i])) : (i += 1) {}
    return i;
}

fn writeAsciiEscape(w: *Io.Writer, b: u8) Io.Writer.Error!void {
    const hex = "0123456789abcdef";
    try switch (b) {
        '"' => w.writeAll("\\\""),
        '\\' => w.writeAll("\\\\"),
        '\n' => w.writeAll("\\n"),
        '\r' => w.writeAll("\\r"),
        '\t' => w.writeAll("\\t"),
        0x00...0x08, 0x0b, 0x0c, 0x0e...0x1f => w.writeAll(&.{
            '\\',
            'u',
            '0',
            '0',
            hex[b >> 4],
            hex[b & 0x0f],
        }),
        else => w.writeByte(b),
    };
}

fn writeEscapedFrom(
    w: *Io.Writer,
    bytes: []const u8,
    start_i: usize,
    start_written: usize,
    max_bytes: usize,
) Io.Writer.Error!void {
    var written: usize = start_written;
    var i: usize = start_i;
    while (i < bytes.len and written < max_bytes) {
        const b = bytes[i];
        if (b < 0x80) {
            if (isPlainAscii(b)) {
                const span = scanPlainAscii(bytes[i..], max_bytes - written);
                try w.writeAll(bytes[i .. i + span]);
                i += span;
                written += span;
                continue;
            }
            const cost: usize = switch (b) {
                '"', '\\', '\n', '\r', '\t' => 2,
                else => 6,
            };
            if (cost > max_bytes - written) break;
            try writeAsciiEscape(w, b);
            written += cost;
            i += 1;
            continue;
        }

        // Escape-free mixed ASCII/UTF-8 span: validate in bulk with
        // `utf8.validUpTo` so alternating ASCII and UTF-8 runs copy in
        // one write rather than bouncing per codepoint.
        const span_end = i + scanNoEscape(bytes[i..], bytes.len - i);
        while (i < span_end) {
            const valid = utf8.validUpTo(bytes[i..span_end]);
            if (valid > 0) {
                if (valid <= max_bytes - written) {
                    try w.writeAll(bytes[i .. i + valid]);
                    written += valid;
                    i += valid;
                } else {
                    var cut = max_bytes - written;
                    while (cut > 0 and (bytes[i + cut] & 0xC0) == 0x80) : (cut -= 1) {}
                    if (cut > 0) try w.writeAll(bytes[i .. i + cut]);
                    return;
                }
            }
            if (i < span_end) {
                if (6 > max_bytes - written) return;
                try w.writeAll("\\uFFFD");
                written += 6;
                i += 1;
            }
        }
    }
}

test writeString {
    var buf: [256]u8 = undefined;
    var w: Io.Writer = .fixed(&buf);

    try writeString(&w, "plain ascii longer than sixteen bytes");
    try testing.expectEqualStrings("\"plain ascii longer than sixteen bytes\"", w.buffered());

    w = .fixed(&buf);
    try writeString(&w, "a\"b\\c\nd\re\tf\x00\x08\x0c\x1f");
    try testing.expectEqualStrings(
        "\"a\\\"b\\\\c\\nd\\re\\tf\\u0000\\u0008\\u000c\\u001f\"",
        w.buffered(),
    );

    w = .fixed(&buf);
    try writeString(&w, "ok\xc3\xa9\xe2\x82\xac\xf0\x9f\x98\x80\xff\xf0\x9f!done");
    try testing.expectEqualStrings(
        "\"ok\xc3\xa9\xe2\x82\xac\xf0\x9f\x98\x80\\uFFFD\\uFFFD\\uFFFD!done\"",
        w.buffered(),
    );
}

test writeStringLimited {
    var buf: [128]u8 = undefined;
    var w: Io.Writer = .fixed(&buf);

    // Codepoint boundary inside a multibyte span.
    try writeStringLimited(&w, "ab\xc3\xa9\xe2\x82\xac", 5);
    try testing.expectEqualStrings("\"ab\xc3\xa9\"", w.buffered());

    // Exact fit on the second codepoint.
    w = .fixed(&buf);
    try writeStringLimited(&w, "ab\xc3\xa9\xe2\x82\xac", 7);
    try testing.expectEqualStrings("\"ab\xc3\xa9\xe2\x82\xac\"", w.buffered());

    // Escape expansion counted against max_bytes.
    w = .fixed(&buf);
    try writeStringLimited(&w, "\x00\x00", 8);
    try testing.expectEqualStrings("\"\\u0000\"", w.buffered());

    // Zero cap still emits an empty JSON string.
    w = .fixed(&buf);
    try writeStringLimited(&w, "anything", 0);
    try testing.expectEqualStrings("\"\"", w.buffered());
}

test comptimeString {
    const cases = .{
        "plain",
        "k\"1\\2\n\t\x01",
        "utf8-\xc3\xa9-\xe2\x82\xac",
        "bad-\xff-\xe2A",
    };
    inline for (cases) |sample| {
        const expected = comptime comptimeString(sample);
        var buf: [128]u8 = undefined;
        var w: Io.Writer = .fixed(&buf);
        try writeString(&w, sample);
        try testing.expectEqualStrings(expected, w.buffered());
    }
}

test StringWriter {
    // Empty output with both buffered and unbuffered writers.
    var out_buf: [256]u8 = undefined;
    var out: Io.Writer = .fixed(&out_buf);
    var stage: [8]u8 = undefined;
    var sw: StringWriter = .init(&out, &stage);
    try sw.finish();
    try testing.expectEqualStrings("\"\"", out.buffered());

    out = .fixed(&out_buf);
    sw = .init(&out, &.{});
    try sw.finish();
    try testing.expectEqualStrings("\"\"", out.buffered());

    // Streaming byte-by-byte across tiny buffer boundaries must match
    // one-shot `writeString` exactly.
    const input = "01234567\xf0\x9f\xe2\x82\xac\"\\\n\x01\xe2A";
    var one_shot_buf: [256]u8 = undefined;
    var one_shot: Io.Writer = .fixed(&one_shot_buf);
    try writeString(&one_shot, input);

    inline for (.{ 0, 1, 3, 8 }) |stage_len| {
        out = .fixed(&out_buf);
        var buf_arr: [stage_len]u8 = undefined;
        var stream: StringWriter = .init(&out, &buf_arr);
        for (input) |b| try stream.writer.writeByte(b);
        try stream.finish();
        try testing.expectEqualStrings(one_shot.buffered(), out.buffered());
    }
}

test {
    testing.refAllDecls(@This());
}
