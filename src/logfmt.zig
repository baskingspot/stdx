//! Strict logfmt: parse one line of `key=value` pairs, and write the pairs
//! back as one line.
//!
//! The grammar follows go-logfmt/logfmt and brandur.org/logfmt: a line of
//! pairs separated by spaces or tabs, each a bare key, `key=`, `key=value`, or
//! `key="quoted value"`. `stdx.log` writes logfmt as a colored development
//! format; this module reads and writes the plain format. The parse allocates
//! nothing: keys, bare values, and quoted values with no escape are slices of
//! the source, decoded quoted values go into a caller-owned scratch buffer,
//! and the entries go into a caller-owned array.
//!
//! Grammar:
//!
//! - One record is one line. A line ends at LF or CRLF. A CR outside a quoted
//!   value that is not followed by LF is `error.InvalidLineEnding`. Blank
//!   lines yield no entries.
//! - Space (0x20) and tab (0x09) separate pairs. Leading and trailing
//!   separators are allowed.
//! - A key is one or more bytes, each greater than 0x20 and not `=`, `"`, or
//!   0x7f. Bytes from 0x80 to 0xff pass through: keys are byte strings, with
//!   no UTF-8 validation and no byte order mark rule. An empty key, a `"`,
//!   0x7f, or a control byte in a key is `error.InvalidKey` at the offending
//!   byte.
//! - A key followed by a separator, a line ending, or the end of the source
//!   with no `=` is a bare key, and its value is null.
//! - After `=`, an empty value ends at a separator, a line ending, or the end
//!   of the source: `x=` at the end of a line, and `x= y=1`, leave `x` with an
//!   empty value and start the next pair at `y`.
//! - A bare value runs to the next separator, line ending, or end of the
//!   source. A `=` or `"` in a bare value is `error.InvalidValue`, and a
//!   control byte is `error.InvalidCharacter`, both at the offending byte. A
//!   backslash is literal.
//! - A quoted value starts with `"` immediately after `=`. It ends at the
//!   first unescaped `"`. A raw byte below 0x20 inside quotes is invalid: a
//!   tab or other control byte is `error.InvalidCharacter` at the byte, and a
//!   line break is `error.UnterminatedQuote` at the opening quote. Bytes from
//!   0x80 to 0xff pass through raw. After the closing quote the next byte is a
//!   separator, a line ending, or the end of the source. A lone CR is
//!   `error.InvalidLineEnding`; any other byte is `error.TrailingCharacters`
//!   at that byte.
//! - A quoted value accepts `\"`, `\\`, `\/`, `\'`, `\b`, `\f`, `\n`, `\r`,
//!   and `\t`, and `\uXXXX` with exactly four hex digits. A surrogate pair
//!   decodes to one UTF-8 codepoint; a lone or unpaired surrogate is
//!   `error.InvalidEscape`. Any other escape byte, a short or non-hex `\u`
//!   sequence, or a high surrogate without a low surrogate is
//!   `error.InvalidEscape` at the backslash that starts it. A backslash before
//!   a line break or the end of the source leaves the quote unterminated:
//!   `error.UnterminatedQuote` at the opening quote.
//! - A control byte is a byte below 0x20 that is not a separator or a line
//!   ending, or 0x7f. A control byte in a key is `error.InvalidKey`, and in a
//!   bare value it is `error.InvalidCharacter`. Raw inside a quoted value, a
//!   control byte below 0x20 is `error.InvalidCharacter` and 0x7f passes
//!   through as data. After a closing quote, any byte other than a separator
//!   or a line ending is `error.TrailingCharacters`.
//!
//! Duplicate keys stay in source order, and `Doc.get` returns the last entry
//! for a key. Every decoded byte comes from an escape or a literal span of a
//! quoted value, and decoding never produces more bytes than the quoted text
//! held, so a scratch buffer of `source.len` bytes always suffices. A full
//! entry array reports `error.EntriesFull` at the start of the pair that did
//! not fit; a full scratch buffer reports `error.ScratchFull` at the source
//! byte being written.
//!
//! `writeEntry` and `write` emit the same grammar. A value is quoted when it
//! holds a byte at or below 0x20, `=`, `"`, or 0x7f; otherwise it is written
//! bare, where backslash is literal. `write` puts one space between pairs and
//! writes no trailing newline, and both writers check the key before writing
//! anything.

const std = @import("std");
const assert = std.debug.assert;
const print = std.debug.print;
const Io = std.Io;
const mem = std.mem;
const testing = std.testing;
const unicode = std.unicode;

const hex = "0123456789abcdef";

/// One parsed pair. `key` and a non-empty `value` point into the caller's
/// source or scratch and stay valid while both live.
pub const Entry = struct {
    /// The key bytes, borrowed from the source.
    key: []const u8,
    /// The value bytes, borrowed from the source or scratch. Null for a bare
    /// key (`flag`). An empty slice for `key=`.
    value: ?[]const u8,
};

/// A parsed record: every entry in source order, duplicates included. The
/// entries are a window into the caller's array.
pub const Doc = struct {
    /// The entries in source order. A repeated key appears once per pair.
    entries: []Entry,

    /// The last entry for `key`, or null when the record has no such key. A
    /// bare-key entry is present, with `value == null`. The scan runs
    /// backwards, so a later pair wins. This is linear in the entry count.
    pub fn get(self: *const Doc, key: []const u8) ?Entry {
        var i = self.entries.len;
        while (i > 0) {
            i -= 1;
            if (mem.eql(u8, self.entries[i].key, key)) return self.entries[i];
        }
        return null;
    }
};

/// Why a parse or write stopped.
pub const Error = error{
    /// A key is empty or holds `=`, `"`, 0x7f, or a control byte.
    InvalidKey,
    /// A bare value holds `=` or `"`.
    InvalidValue,
    /// A control byte appears in a bare value, or a byte below 0x20 appears
    /// raw inside a quoted value.
    InvalidCharacter,
    /// A CR outside a quoted value is not followed by LF.
    InvalidLineEnding,
    /// A quoted value reaches a line break or the end of the source with no
    /// closing quote.
    UnterminatedQuote,
    /// A quoted value holds an escape that is not in the grammar, including a
    /// malformed `\u` sequence or a lone surrogate.
    InvalidEscape,
    /// A closing quote is followed by a byte other than a separator, LF, CR,
    /// or the end of the source. A lone CR reports `InvalidLineEnding`.
    TrailingCharacters,
    /// The caller's entry array is full.
    EntriesFull,
    /// The caller's scratch buffer is full.
    ScratchFull,
};

/// Where a parse stopped, and why. `parse` fills every field before it
/// returns an error, and writes nothing at all when the parse succeeds.
pub const Diagnostics = struct {
    /// Byte offset into the original source. For `EntriesFull` this is the
    /// start of the pair that did not fit; for `ScratchFull` it is the source
    /// byte being written when the scratch ran out.
    offset: usize,
    /// The 1-based line of `offset`, counted on the original bytes.
    line: u32,
    /// The 1-based byte column of `offset` from the last newline before it.
    column: u32,
    /// The failure.
    problem: Error,

    /// The problem in a few words, for a log line.
    pub fn message(self: Diagnostics) []const u8 {
        return switch (self.problem) {
            error.InvalidKey => "invalid key",
            error.InvalidValue => "invalid value",
            error.InvalidCharacter => "control byte",
            error.InvalidLineEnding => "bare carriage return",
            error.UnterminatedQuote => "unterminated quote",
            error.InvalidEscape => "invalid escape",
            error.TrailingCharacters => "characters after a quoted value",
            error.EntriesFull => "no room for another entry",
            error.ScratchFull => "scratch buffer full",
        };
    }
};

/// Options for `parse`.
// ast-grep-ignore: public-struct-field-default -- options bag: call sites override one knob
pub const ParseOptions = struct {
    /// Filled on a failed parse. Untouched when the parse succeeds.
    diagnostics: ?*Diagnostics = null,
};

/// Parse `source` into `entries`, with decoded quoted values going into
/// `scratch`.
///
/// The source may hold several lines separated by LF or CRLF. Every key,
/// every bare key, every bare value, and every quoted value without an escape
/// is a slice of `source`. A quoted value with at least one escape is copied
/// and decoded into `scratch`; decoding is never longer than the decoded
/// value's text, so a scratch buffer of `source.len` bytes always suffices.
/// Nothing is allocated. The returned `Doc` is a window into `entries`, and
/// `entries`, `scratch`, and `source` must outlive it and must not move while
/// it is in use.
///
/// A capacity that is too small is an error, not a panic: `error.EntriesFull`
/// when the source holds more pairs than `entries`, and `error.ScratchFull`
/// when a decoded value needs more bytes than `scratch` holds. A caller that
/// does not know the pair count allocates `entries` from an arena and retries
/// on `error.EntriesFull`.
///
/// A failure returns one of `Error`. Set `options.diagnostics` to a
/// `Diagnostics` value to receive the position of the byte that stopped the
/// parse. The parser writes into that value directly, and leaves it untouched
/// when the parse succeeds.
pub fn parse(
    source: []const u8,
    entries: []Entry,
    scratch: []u8,
    options: ParseOptions,
) Error!Doc {
    var parser: Parser = .init(source, entries, scratch, options.diagnostics);
    return parser.run();
}

/// The bytes of 1-based `line`, without the line terminator and without the
/// CR of a CRLF terminator. The result is empty when `line` is zero or past
/// the last line. Use it to show the diagnostics for a failed parse beside
/// the text that caused them.
pub fn lineText(source: []const u8, line: u32) []const u8 {
    if (line == 0) return "";
    var start: usize = 0;
    var n: u32 = 1;
    while (n < line) : (n += 1) {
        const end = mem.findScalarPos(u8, source, start, '\n') orelse return "";
        start = end + 1;
    }
    const end = mem.findScalarPos(u8, source, start, '\n') orelse source.len;
    const stop = if (end > start and source[end - 1] == '\r') end - 1 else end;
    return source[start..stop];
}

/// Write one entry as logfmt: the key, then, when `entry.value` is not null,
/// `=` and the value.
///
/// A null value writes the key alone (a bare key), and an empty value writes
/// `key=`. A value is written bare when every byte is above 0x20 and not `=`,
/// `"`, or 0x7f; otherwise it is double-quoted. Quoted output escapes `"` and
/// `\`, writes LF, CR, and tab as `\n`, `\r`, and `\t`, writes every other
/// control byte and 0x7f as `\u00xx` with lowercase hex digits, and writes
/// bytes from 0x80 to 0xff raw.
///
/// `entry.key` must satisfy the parser's key rule; an invalid key returns
/// `error.InvalidKey` before any byte is written. The output is not
/// terminated by a newline.
pub fn writeEntry(w: *Io.Writer, entry: Entry) (Error || Io.Writer.Error)!void {
    if (!validKey(entry.key)) return error.InvalidKey;
    try w.writeAll(entry.key);
    const value = entry.value orelse return;
    try w.writeByte('=');
    if (value.len == 0) return;
    if (!needsQuoting(value)) {
        try w.writeAll(value);
        return;
    }
    try w.writeByte('"');
    try writeQuoted(w, value);
    try w.writeByte('"');
}

/// Write `entries` as one logfmt line: each entry through `writeEntry`, with
/// one space between pairs and no leading space, trailing space, or trailing
/// newline. An empty `entries` slice writes nothing.
///
/// Every key is checked before the first byte is written, so an invalid key
/// returns `error.InvalidKey` and leaves the writer untouched. The output
/// parses back to the same keys and values.
pub fn write(w: *Io.Writer, entries: []const Entry) (Error || Io.Writer.Error)!void {
    for (entries) |entry| {
        if (!validKey(entry.key)) return error.InvalidKey;
    }
    for (entries, 0..) |entry, i| {
        if (i != 0) try w.writeByte(' ');
        try writeEntry(w, entry);
    }
}

/// The single-pass scanner. `pos` is the next byte to read, and `written` is
/// the next free byte in `scratch`.
const Parser = struct {
    source: []const u8,
    pos: usize,
    entries: []Entry,
    count: usize,
    scratch: []u8,
    written: usize,
    /// The caller's struct, or null when the caller asked for no position.
    diagnostics: ?*Diagnostics,

    fn init(
        source: []const u8,
        entries: []Entry,
        scratch: []u8,
        diagnostics: ?*Diagnostics,
    ) Parser {
        return .{
            .source = source,
            .pos = 0,
            .entries = entries,
            .count = 0,
            .scratch = scratch,
            .written = 0,
            .diagnostics = diagnostics,
        };
    }

    fn run(self: *Parser) Error!Doc {
        while (self.pos < self.source.len) try self.line();
        return .{ .entries = self.entries[0..self.count] };
    }

    /// Pairs until the end of the line or the end of the source.
    fn line(self: *Parser) Error!void {
        while (true) {
            self.skipBlanks();
            if (self.pos >= self.source.len) return;
            switch (self.source[self.pos]) {
                '\n' => {
                    self.pos += 1;
                    return;
                },
                '\r' => return self.lineBreak(),
                else => try self.pair(),
            }
        }
    }

    fn pair(self: *Parser) Error!void {
        const start = self.pos;
        const key_bytes = try self.key();
        if (self.pos < self.source.len and self.source[self.pos] == '=') {
            self.pos += 1;
            const value_bytes = try self.value();
            try self.append(.{ .key = key_bytes, .value = value_bytes }, start);
            return;
        }
        try self.append(.{ .key = key_bytes, .value = null }, start);
    }

    /// A key: bytes greater than 0x20 other than `=`, `"`, and 0x7f, ending at
    /// `=` or at a separator, a line ending, or the end of the source.
    fn key(self: *Parser) Error![]const u8 {
        const start = self.pos;
        while (self.pos < self.source.len) {
            const byte = self.source[self.pos];
            if (byte == '=' or isBlank(byte) or byte == '\n' or byte == '\r') break;
            if (!isKeyByte(byte)) return self.fail(error.InvalidKey, self.pos);
            self.pos += 1;
        }
        if (self.pos == start) return self.fail(error.InvalidKey, start);
        return self.source[start..self.pos];
    }

    /// A value after `=`: quoted, bare, or empty when the next byte is a
    /// separator, a line ending, or the end of the source.
    fn value(self: *Parser) Error![]const u8 {
        if (self.pos >= self.source.len) return self.source[self.pos..self.pos];
        const byte = self.source[self.pos];
        if (byte == '"') return self.quoted();
        if (isBlank(byte) or byte == '\n' or byte == '\r') {
            return self.source[self.pos..self.pos];
        }
        return self.bare();
    }

    fn bare(self: *Parser) Error![]const u8 {
        const start = self.pos;
        while (self.pos < self.source.len) {
            const byte = self.source[self.pos];
            if (isBlank(byte) or byte == '\n' or byte == '\r') break;
            if (byte == '=' or byte == '"') return self.fail(error.InvalidValue, self.pos);
            if (isControl(byte)) return self.fail(error.InvalidCharacter, self.pos);
            self.pos += 1;
        }
        return self.source[start..self.pos];
    }

    /// A double-quoted value. A literal run is copied into scratch only once
    /// an escape appears; a value with no escape stays a slice of the source.
    fn quoted(self: *Parser) Error![]const u8 {
        const open = self.pos;
        self.pos += 1;
        var copy_start: ?usize = null;
        var segment_start = self.pos;
        var i = self.pos;
        while (i < self.source.len) {
            const byte = self.source[i];
            if (byte == '"') {
                const value_bytes: []const u8 = if (copy_start) |start| blk: {
                    try self.copySpan(segment_start, i);
                    break :blk self.scratch[start..self.written];
                } else self.source[open + 1 .. i];
                self.pos = i + 1;
                try self.quotedTrailer();
                return value_bytes;
            }
            if (byte == '\n' or
                (byte == '\r' and i + 1 < self.source.len and self.source[i + 1] == '\n'))
            {
                return self.fail(error.UnterminatedQuote, open);
            }
            if (byte == '\r' or byte < 0x20) return self.fail(error.InvalidCharacter, i);
            if (byte == '\\') {
                if (copy_start == null) copy_start = self.written;
                try self.copySpan(segment_start, i);
                i = try self.decodeEscape(open, i);
                segment_start = i;
                continue;
            }
            i += 1;
        }
        return self.fail(error.UnterminatedQuote, open);
    }

    /// After a closing quote: a separator, a line ending, or the end of the
    /// source. A lone CR reaches `lineBreak`, which names it.
    fn quotedTrailer(self: *Parser) Error!void {
        if (self.pos >= self.source.len) return;
        switch (self.source[self.pos]) {
            ' ', '\t', '\n', '\r' => {},
            else => return self.fail(error.TrailingCharacters, self.pos),
        }
    }

    /// Decode the escape at `at`, whose leading backslash is already copied
    /// into scratch, and return the index after the escape.
    fn decodeEscape(self: *Parser, open: usize, at: usize) Error!usize {
        if (at + 1 >= self.source.len) return self.fail(error.UnterminatedQuote, open);
        const byte = self.source[at + 1];
        const decoded: u8 = switch (byte) {
            '"' => '"',
            '\\' => '\\',
            '/' => '/',
            '\'' => '\'',
            'b' => 0x08,
            'f' => 0x0c,
            'n' => '\n',
            'r' => '\r',
            't' => '\t',
            'u' => return self.decodeUnicode(open, at),
            '\n' => return self.fail(error.UnterminatedQuote, open),
            '\r' => {
                if (at + 2 < self.source.len and self.source[at + 2] == '\n') {
                    return self.fail(error.UnterminatedQuote, open);
                }
                return self.fail(error.InvalidCharacter, at + 1);
            },
            else => return self.fail(error.InvalidEscape, at),
        };
        try self.pushByte(decoded, at);
        return at + 2;
    }

    /// Decode `\uXXXX` starting at `at` (the backslash), joining a surrogate
    /// pair into one UTF-8 codepoint.
    fn decodeUnicode(self: *Parser, open: usize, at: usize) Error!usize {
        const first = try self.readHex4(open, at, at + 2);
        var codepoint: u21 = first;
        var end = at + 6;
        if (first >= 0xD800 and first <= 0xDBFF) {
            if (at + 7 >= self.source.len or
                self.source[at + 6] != '\\' or self.source[at + 7] != 'u')
            {
                return self.fail(error.InvalidEscape, at);
            }
            const second = try self.readHex4(open, at, at + 8);
            if (second < 0xDC00 or second > 0xDFFF) {
                return self.fail(error.InvalidEscape, at);
            }
            const high: u21 = first - 0xD800;
            const low: u21 = second - 0xDC00;
            codepoint = 0x10000 + (high << 10) + low;
            end = at + 12;
        } else if (first >= 0xDC00 and first <= 0xDFFF) {
            return self.fail(error.InvalidEscape, at);
        }
        var encoded: [4]u8 = undefined;
        const len = unicode.utf8Encode(codepoint, &encoded) catch
            return self.fail(error.InvalidEscape, at);
        try self.appendDecoded(at, encoded[0..len]);
        return end;
    }

    /// Four hex digits starting at `start`. A line break in the digits leaves
    /// the quote unterminated; a missing or non-hex byte is `InvalidEscape`
    /// at `origin`.
    fn readHex4(self: *Parser, open: usize, origin: usize, start: usize) Error!u16 {
        var digits: u16 = 0;
        var i = start;
        var n: usize = 0;
        while (n < 4) : (n += 1) {
            if (i >= self.source.len) return self.fail(error.InvalidEscape, origin);
            const byte = self.source[i];
            if (byte == '\n' or
                (byte == '\r' and i + 1 < self.source.len and self.source[i + 1] == '\n'))
            {
                return self.fail(error.UnterminatedQuote, open);
            }
            const digit = hexDigit(byte) orelse return self.fail(error.InvalidEscape, origin);
            digits = (digits << 4) | digit;
            i += 1;
        }
        return digits;
    }

    /// Copy the literal source bytes `start..end` into scratch. A full buffer
    /// reports the source offset of the first byte that did not fit.
    fn copySpan(self: *Parser, start: usize, end: usize) Error!void {
        const bytes = self.source[start..end];
        const free = self.scratch.len - self.written;
        if (bytes.len > free) return self.fail(error.ScratchFull, start + free);
        @memcpy(self.scratch[self.written..][0..bytes.len], bytes);
        self.written += bytes.len;
    }

    fn pushByte(self: *Parser, byte: u8, origin: usize) Error!void {
        if (self.written == self.scratch.len) return self.fail(error.ScratchFull, origin);
        self.scratch[self.written] = byte;
        self.written += 1;
    }

    /// Copy decoded bytes of one escape. A full buffer reports `origin`, the
    /// backslash that produced them.
    fn appendDecoded(self: *Parser, origin: usize, bytes: []const u8) Error!void {
        if (bytes.len > self.scratch.len - self.written) {
            return self.fail(error.ScratchFull, origin);
        }
        @memcpy(self.scratch[self.written..][0..bytes.len], bytes);
        self.written += bytes.len;
    }

    fn append(self: *Parser, entry: Entry, start: usize) Error!void {
        if (self.count == self.entries.len) return self.fail(error.EntriesFull, start);
        self.entries[self.count] = entry;
        self.count += 1;
    }

    /// Consume the rest of a CRLF line ending, or name a bare CR.
    fn lineBreak(self: *Parser) Error!void {
        if (self.pos + 1 < self.source.len and self.source[self.pos + 1] == '\n') {
            self.pos += 2;
            return;
        }
        return self.fail(error.InvalidLineEnding, self.pos);
    }

    fn skipBlanks(self: *Parser) void {
        while (self.pos < self.source.len and isBlank(self.source[self.pos])) self.pos += 1;
    }

    fn fail(self: *Parser, problem: Error, origin: usize) Error {
        if (self.diagnostics) |diagnostics| {
            noteError(diagnostics, self.source, origin, problem);
        }
        return problem;
    }
};

/// Fill `diagnostics` with the position and the cause of a failure at
/// `offset`.
fn noteError(diagnostics: *Diagnostics, source: []const u8, offset: usize, problem: Error) void {
    assert(offset <= source.len);
    const before = source[0..offset];
    const line_start = if (mem.findScalarLast(u8, before, '\n')) |newline| newline + 1 else 0;
    diagnostics.* = .{
        .offset = offset,
        .line = @intCast(1 + mem.count(u8, before, "\n")),
        .column = @intCast(offset - line_start + 1),
        .problem = problem,
    };
}

fn isBlank(byte: u8) bool {
    return byte == ' ' or byte == '\t';
}

/// A byte below 0x20 that is not a separator or a line ending, or 0x7f.
fn isControl(byte: u8) bool {
    return byte == 0x7f or
        (byte < 0x20 and byte != '\t' and byte != '\n' and byte != '\r');
}

fn isKeyByte(byte: u8) bool {
    return byte > 0x20 and byte != '=' and byte != '"' and byte != 0x7f;
}

fn validKey(key: []const u8) bool {
    if (key.len == 0) return false;
    for (key) |byte| {
        if (!isKeyByte(byte)) return false;
    }
    return true;
}

fn hexDigit(byte: u8) ?u16 {
    return switch (byte) {
        '0'...'9' => byte - '0',
        'a'...'f' => byte - 'a' + 10,
        'A'...'F' => byte - 'A' + 10,
        else => null,
    };
}

fn needsQuoting(value: []const u8) bool {
    for (value) |byte| {
        if (byte <= 0x20 or byte == '=' or byte == '"' or byte == 0x7f) return true;
    }
    return false;
}

fn writeQuoted(w: *Io.Writer, value: []const u8) Io.Writer.Error!void {
    for (value) |byte| {
        switch (byte) {
            '"' => try w.writeAll("\\\""),
            '\\' => try w.writeAll("\\\\"),
            '\n' => try w.writeAll("\\n"),
            '\r' => try w.writeAll("\\r"),
            '\t' => try w.writeAll("\\t"),
            0x00...0x08, 0x0b, 0x0c, 0x0e...0x1f, 0x7f => {
                try w.writeAll("\\u00");
                try w.writeByte(hex[byte >> 4]);
                try w.writeByte(hex[byte & 0x0f]);
            },
            else => try w.writeByte(byte),
        }
    }
}

test parse {
    const source =
        "level=info msg=\"connection accepted\" active\n" ++
        "\tpath=/health count=2  \n" ++
        "\n" ++
        "flag= value=\n" ++
        "bare";
    var entries: [16]Entry = undefined;
    var scratch: [source.len]u8 = undefined;
    const doc = try expectDoc(source, &entries, &scratch);

    try testing.expectEqual(@as(usize, 8), doc.entries.len);
    try testing.expectEqualStrings("level", doc.entries[0].key);
    try testing.expectEqualStrings("info", doc.entries[0].value.?);
    try testing.expectEqualStrings("msg", doc.entries[1].key);
    try testing.expectEqualStrings("connection accepted", doc.entries[1].value.?);
    try testing.expectEqualStrings("active", doc.entries[2].key);
    try testing.expect(doc.entries[2].value == null);
    try testing.expectEqualStrings("path", doc.entries[3].key);
    try testing.expectEqualStrings("/health", doc.entries[3].value.?);
    try testing.expectEqualStrings("count", doc.entries[4].key);
    try testing.expectEqualStrings("2", doc.entries[4].value.?);
    try testing.expectEqualStrings("flag", doc.entries[5].key);
    try testing.expectEqualStrings("", doc.entries[5].value.?);
    try testing.expectEqualStrings("value", doc.entries[6].key);
    try testing.expectEqualStrings("", doc.entries[6].value.?);
    try testing.expectEqualStrings("bare", doc.entries[7].key);
    try testing.expect(doc.entries[7].value == null);

    // A bare key, a bare value, and an unescaped quoted value borrow the
    // source bytes.
    try testing.expectEqual(@intFromPtr(source.ptr), @intFromPtr(doc.entries[0].key.ptr));
}

test "duplicate keys keep their order and get returns the last" {
    var entries: [8]Entry = undefined;
    var scratch: [32]u8 = undefined;
    const doc = try expectDoc("a=1 a=2 active a=3\n", &entries, &scratch);

    try testing.expectEqual(@as(usize, 4), doc.entries.len);
    try testing.expectEqualStrings("1", doc.entries[0].value.?);
    try testing.expectEqualStrings("2", doc.entries[1].value.?);
    try testing.expect(doc.entries[2].value == null);
    try testing.expectEqualStrings("3", doc.entries[3].value.?);
    try testing.expectEqualStrings("3", doc.get("a").?.value.?);

    // A bare key is present with a null value, not absent.
    const bare = doc.get("active").?;
    try testing.expectEqualStrings("active", bare.key);
    try testing.expect(bare.value == null);
    try testing.expect(doc.get("missing") == null);
}

test "tabs and spaces separate pairs and edges are trimmed" {
    var entries: [8]Entry = undefined;
    var scratch: [16]u8 = undefined;
    const doc = try expectDoc(" \t a=1\tb=2  \n\tc=3 ", &entries, &scratch);
    try testing.expectEqual(@as(usize, 3), doc.entries.len);
    try testing.expectEqualStrings("1", doc.get("a").?.value.?);
    try testing.expectEqualStrings("2", doc.get("b").?.value.?);
    try testing.expectEqualStrings("3", doc.get("c").?.value.?);
}

test "quoted values" {
    var entries: [8]Entry = undefined;
    var scratch: [256]u8 = undefined;

    // Spaces, `=`, quotes, backslashes, and non-ASCII stay in the value.
    const doc = try expectDoc(
        \\a="one two" b="x=y" c="say \"hi\"" d="a\\b" e="héllo 世界" f=""
        \\
    , &entries, &scratch);
    try testing.expectEqualStrings("one two", doc.get("a").?.value.?);
    try testing.expectEqualStrings("x=y", doc.get("b").?.value.?);
    try testing.expectEqualStrings("say \"hi\"", doc.get("c").?.value.?);
    try testing.expectEqualStrings("a\\b", doc.get("d").?.value.?);
    try testing.expectEqualStrings("héllo 世界", doc.get("e").?.value.?);
    try testing.expectEqualStrings("", doc.get("f").?.value.?);
    try testing.expect(doc.get("f").?.value != null);

    // Every accepted escape in one value.
    const escapes = try expectDoc(
        \\a="\"\\\/\'\b\f\n\r\t"
        \\
    , &entries, &scratch);
    try testing.expectEqualStrings("\"\\/'", escapes.get("a").?.value.?[0..4]);
    try testing.expectEqualStrings("\x08\x0c\n\r\t", escapes.get("a").?.value.?[4..]);

    // A BMP `\u` escape and a surrogate pair.
    const unicode_doc = try expectDoc(
        \\a="\u00e9\u4e16" b="\uD83D\uDE00" c="\u0000\u007f\u0080"
        \\
    , &entries, &scratch);
    try testing.expectEqualStrings("é世", unicode_doc.get("a").?.value.?);
    try testing.expectEqualStrings("😀", unicode_doc.get("b").?.value.?);
    try testing.expectEqualStrings("\x00\x7f\xc2\x80", unicode_doc.get("c").?.value.?);
}

test "borrowed slices and scratch decoding" {
    const source = "k=v q=\"plain\" e=\"a\\nb\" bare\n";
    const quoted_at = mem.find(u8, source, "plain").?;
    var entries: [8]Entry = undefined;
    var scratch: [source.len]u8 = undefined;
    const doc = try expectDoc(source, &entries, &scratch);

    // A key, a bare value, and an unescaped quoted value point into source.
    try testing.expectEqual(@intFromPtr(source.ptr), @intFromPtr(doc.entries[0].key.ptr));
    try testing.expectEqual(
        @intFromPtr(source.ptr) + mem.find(u8, source, "v").?,
        @intFromPtr(doc.entries[0].value.?.ptr),
    );
    try testing.expectEqual(
        @intFromPtr(source.ptr) + quoted_at,
        @intFromPtr(doc.entries[1].value.?.ptr),
    );
    try testing.expectEqual(
        @intFromPtr(source.ptr) + mem.find(u8, source, "bare").?,
        @intFromPtr(doc.entries[3].key.ptr),
    );

    // A quoted value with an escape points into scratch.
    const decoded = doc.entries[2].value.?;
    try testing.expectEqualStrings("a\nb", decoded);
    try testing.expectEqual(@intFromPtr(&scratch), @intFromPtr(decoded.ptr));

    // The decoded value holds every byte of the inner text, escapes decoded.
    const inner = source[mem.find(u8, source, "\"a").? + 1 .. mem.find(u8, source, "\" bare").?];
    try testing.expectEqual(inner.len - 1, decoded.len);

    // An empty quoted value borrows the source at its closing quote.
    var other: [4]Entry = undefined;
    const empty_source = "e=\"\"\n";
    const empty = try expectDoc(empty_source, &other, &scratch);
    try testing.expectEqualStrings("", empty.get("e").?.value.?);
    try testing.expectEqual(
        @intFromPtr(empty_source.ptr) + 3,
        @intFromPtr(empty.get("e").?.value.?.ptr),
    );
}

test "empty values and quoted boundaries" {
    var entries: [8]Entry = undefined;
    var scratch: [64]u8 = undefined;

    // A space after `=` ends an empty value and starts the next pair.
    const doc = try expectDoc("x= y=1", &entries, &scratch);
    try testing.expectEqual(@as(usize, 2), doc.entries.len);
    try testing.expectEqualStrings("x", doc.entries[0].key);
    try testing.expectEqualStrings("", doc.entries[0].value.?);
    try testing.expectEqualStrings("y", doc.entries[1].key);
    try testing.expectEqualStrings("1", doc.entries[1].value.?);

    // Trailing space after `=` is the same empty value.
    const trailing = try expectDoc("x= ", &entries, &scratch);
    try testing.expectEqualStrings("", trailing.get("x").?.value.?);

    // `=` at the end of the source, and an empty quoted value.
    const at_end = try expectDoc("x=", &entries, &scratch);
    try testing.expectEqualStrings("", at_end.get("x").?.value.?);
    const quoted = try expectDoc("x=\"\"", &entries, &scratch);
    try testing.expectEqualStrings("", quoted.get("x").?.value.?);

    // A quoted value followed by a separator starts the next pair.
    const next = try expectDoc("x=\"a b\" y=2", &entries, &scratch);
    try testing.expectEqualStrings("a b", next.get("x").?.value.?);
    try testing.expectEqualStrings("2", next.get("y").?.value.?);

    // A quote inside a bare value is an error, not the start of a quote.
    try testing.expectError(error.InvalidValue, parse("x=a\"b", &entries, &scratch, .{}));
    try testing.expectError(error.InvalidValue, parse("x=a=b", &entries, &scratch, .{}));
}

test "empty and short sources" {
    var entries: [4]Entry = undefined;
    var scratch: [16]u8 = undefined;

    try testing.expectEqual(@as(usize, 0), (try expectDoc("", &entries, &scratch)).entries.len);
    const blank = try expectDoc("\n\r\n\n", &entries, &scratch);
    try testing.expectEqual(@as(usize, 0), blank.entries.len);
    try testing.expectEqual(@as(usize, 0), (try expectDoc(" \t ", &entries, &scratch)).entries.len);

    const bare = try expectDoc("flag", &entries, &scratch);
    try testing.expectEqual(@as(usize, 1), bare.entries.len);
    try testing.expectEqualStrings("flag", bare.entries[0].key);
    try testing.expect(bare.entries[0].value == null);

    const no_newline = try expectDoc("a=last\nb=last", &entries, &scratch);
    try testing.expectEqualStrings("last", no_newline.get("a").?.value.?);
    try testing.expectEqualStrings("last", no_newline.get("b").?.value.?);
}

test "multiple lines LF and CRLF" {
    var entries: [8]Entry = undefined;
    var scratch: [64]u8 = undefined;

    const lf = try expectDoc("a=1\nb=2\n\nc=3\n", &entries, &scratch);
    try testing.expectEqual(@as(usize, 3), lf.entries.len);
    try testing.expectEqualStrings("1", lf.get("a").?.value.?);
    try testing.expectEqualStrings("2", lf.get("b").?.value.?);
    try testing.expectEqualStrings("3", lf.get("c").?.value.?);

    const crlf = try expectDoc("a=1\r\nb=2\r\n\r\nc=3\r\n", &entries, &scratch);
    try testing.expectEqual(@as(usize, 3), crlf.entries.len);
    try testing.expectEqualStrings("1", crlf.get("a").?.value.?);
    try testing.expectEqualStrings("2", crlf.get("b").?.value.?);
    try testing.expectEqualStrings("3", crlf.get("c").?.value.?);
}

test "control bytes and line endings" {
    var entries: [8]Entry = undefined;
    var scratch: [64]u8 = undefined;

    // Bytes from 0x80 to 0xff pass through in keys, bare values, and quoted
    // values, with no UTF-8 validation.
    const bytes = try expectDoc("\x80\xff=v \xfe k=\"\x80\"\n", &entries, &scratch);
    try testing.expectEqual(@as(usize, 3), bytes.entries.len);
    try testing.expectEqualStrings("\x80\xff", bytes.entries[0].key);
    try testing.expectEqualStrings("v", bytes.entries[0].value.?);
    try testing.expectEqualStrings("\xfe", bytes.entries[1].key);
    try testing.expectEqualStrings("\x80", bytes.get("k").?.value.?);

    // A backslash is literal in a bare value and in a key.
    const slashes = try expectDoc("a\\b=c\\d\n", &entries, &scratch);
    try testing.expectEqualStrings("a\\b", slashes.entries[0].key);
    try testing.expectEqualStrings("c\\d", slashes.entries[0].value.?);

    // 0x7f passes through raw inside quotes, and a control byte does not.
    const del = try expectDoc("k=\"\x7f\"\n", &entries, &scratch);
    try testing.expectEqualStrings("\x7f", del.get("k").?.value.?);

    // Inside quotes a raw tab is a control byte, a CRLF or LF is a line
    // break before the quote closes, and a lone CR is a control byte.
    try expectParseError("a=\"x\ty\"", error.InvalidCharacter);
    try expectParseError("a=\"x\r\"", error.InvalidCharacter);
    try expectParseError("a=\"x\ny\"", error.UnterminatedQuote);
    try expectParseError("a=\"x\r\ny\"", error.UnterminatedQuote);
    try expectParseError("a=\"\\\ny\"", error.UnterminatedQuote);
    try expectParseError("a=\"\\\r\ny\"", error.UnterminatedQuote);

    // Outside quotes a lone CR is a line ending error; a CRLF is a line end.
    try expectParseError("a=1\rb=2", error.InvalidLineEnding);
    try expectParseError("a=1\r", error.InvalidLineEnding);
    try expectParseError("ab\r", error.InvalidLineEnding);
    try expectParseError("a=\"x\"\r", error.InvalidLineEnding);

    // Control bytes in a key are InvalidKey, and in a bare value or after a
    // closing quote they are InvalidCharacter and TrailingCharacters.
    try expectParseError("a\x01b=1", error.InvalidKey);
    try expectParseError("\x01=1", error.InvalidKey);
    try expectParseError("a\x7fb=1", error.InvalidKey);
    try expectParseError("a\"b=1", error.InvalidKey);
    try expectParseError("=1", error.InvalidKey);
    try expectParseError("\"k\"=1", error.InvalidKey);
    try expectParseError("a=x\x01", error.InvalidCharacter);
    try expectParseError("a=x\x7f", error.InvalidCharacter);
    try expectParseError("a=\"x\"\x01", error.TrailingCharacters);
    try expectParseError("a=\"x\"y", error.TrailingCharacters);
}

test "quoted escapes reject bad forms" {
    try expectParseError("a=\"\\q\"", error.InvalidEscape);
    try expectParseError("a=\"\\u12\"", error.InvalidEscape);
    try expectParseError("a=\"\\u12G4\"", error.InvalidEscape);
    try expectParseError("a=\"\\u12", error.InvalidEscape);
    try expectParseError("a=\"\\uD83D\"", error.InvalidEscape);
    try expectParseError("a=\"\\uD83D\\u0041\"", error.InvalidEscape);
    try expectParseError("a=\"\\uD83D\\uD83D\"", error.InvalidEscape);
    try expectParseError("a=\"\\uDE00\"", error.InvalidEscape);
    try expectParseError("a=\"\\", error.UnterminatedQuote);
    try expectParseError("a=\"\\u12\n", error.UnterminatedQuote);
    try expectParseError("a=\"\\u12\rx\"", error.InvalidEscape);
}

test "diagnostics" {
    var entries: [8]Entry = undefined;
    var scratch: [32]u8 = undefined;

    const Case = struct {
        source: []const u8,
        problem: Error,
        line: u32,
        column: u32,
        offset: usize,
    };
    const cases = [_]Case{
        // A bad key reports the first offending byte: an empty key, a quote, a
        // control byte, or DEL.
        .{
            .source = "=v",
            .problem = error.InvalidKey,
            .line = 1,
            .column = 1,
            .offset = 0,
        },
        .{
            .source = "a\"b=1",
            .problem = error.InvalidKey,
            .line = 1,
            .column = 2,
            .offset = 1,
        },
        .{
            .source = "a\x01b=1",
            .problem = error.InvalidKey,
            .line = 1,
            .column = 2,
            .offset = 1,
        },
        .{
            .source = "a\x7f=1",
            .problem = error.InvalidKey,
            .line = 1,
            .column = 2,
            .offset = 1,
        },
        .{
            .source = "\"k\"=1",
            .problem = error.InvalidKey,
            .line = 1,
            .column = 1,
            .offset = 0,
        },
        // `=` or `"` in a bare value is InvalidValue at the byte.
        .{
            .source = "a=b=c",
            .problem = error.InvalidValue,
            .line = 1,
            .column = 4,
            .offset = 3,
        },
        .{
            .source = "a=b\"c",
            .problem = error.InvalidValue,
            .line = 1,
            .column = 4,
            .offset = 3,
        },
        // A quoted value ends at the line break or the end of the source.
        .{
            .source = "a=\"x",
            .problem = error.UnterminatedQuote,
            .line = 1,
            .column = 3,
            .offset = 2,
        },
        .{
            .source = "a=\"x\nb=1",
            .problem = error.UnterminatedQuote,
            .line = 1,
            .column = 3,
            .offset = 2,
        },
        .{
            .source = "a=\"x\r\nb=1",
            .problem = error.UnterminatedQuote,
            .line = 1,
            .column = 3,
            .offset = 2,
        },
        // An escape error points at the backslash.
        .{
            .source = "a=\"\\q\"",
            .problem = error.InvalidEscape,
            .line = 1,
            .column = 4,
            .offset = 3,
        },
        .{
            .source = "a=\"\\u12\"",
            .problem = error.InvalidEscape,
            .line = 1,
            .column = 4,
            .offset = 3,
        },
        .{
            .source = "a=\"\\uDE00\"",
            .problem = error.InvalidEscape,
            .line = 1,
            .column = 4,
            .offset = 3,
        },
        .{
            .source = "a=\"\\uD83D\\u0041\"",
            .problem = error.InvalidEscape,
            .line = 1,
            .column = 4,
            .offset = 3,
        },
        // Text after a closing quote reports the first extra byte.
        .{
            .source = "a=\"x\"y",
            .problem = error.TrailingCharacters,
            .line = 1,
            .column = 6,
            .offset = 5,
        },
        .{
            .source = "a=\"x\" y=\"z\"w",
            .problem = error.TrailingCharacters,
            .line = 1,
            .column = 12,
            .offset = 11,
        },
        // A raw control byte inside a quoted or bare value.
        .{
            .source = "a=\"x\ty\"",
            .problem = error.InvalidCharacter,
            .line = 1,
            .column = 5,
            .offset = 4,
        },
        .{
            .source = "a=\"x\r\"",
            .problem = error.InvalidCharacter,
            .line = 1,
            .column = 5,
            .offset = 4,
        },
        .{
            .source = "a=b\x01",
            .problem = error.InvalidCharacter,
            .line = 1,
            .column = 4,
            .offset = 3,
        },
        .{
            .source = "a=b\x7f",
            .problem = error.InvalidCharacter,
            .line = 1,
            .column = 4,
            .offset = 3,
        },
        // A lone CR is named in every outside-quote position.
        .{
            .source = "a=1\rb=2",
            .problem = error.InvalidLineEnding,
            .line = 1,
            .column = 4,
            .offset = 3,
        },
        .{
            .source = "a=1\r",
            .problem = error.InvalidLineEnding,
            .line = 1,
            .column = 4,
            .offset = 3,
        },
        .{
            .source = "ab\r",
            .problem = error.InvalidLineEnding,
            .line = 1,
            .column = 3,
            .offset = 2,
        },
        .{
            .source = "a=\"x\"\r",
            .problem = error.InvalidLineEnding,
            .line = 1,
            .column = 6,
            .offset = 5,
        },
        .{
            .source = "\r",
            .problem = error.InvalidLineEnding,
            .line = 1,
            .column = 1,
            .offset = 0,
        },
        // Lines and columns count the original bytes, CRLF included.
        .{
            .source = "a=1\r\nb=2=c\n",
            .problem = error.InvalidValue,
            .line = 2,
            .column = 4,
            .offset = 8,
        },
        .{
            .source = "a=1\n\nb=\x01\n",
            .problem = error.InvalidCharacter,
            .line = 3,
            .column = 3,
            .offset = 7,
        },
    };
    for (cases) |case| {
        const d = try expectFailure(case.source, &entries, &scratch, case.problem);
        try testing.expectEqual(case.problem, d.problem);
        try testing.expectEqual(case.line, d.line);
        try testing.expectEqual(case.column, d.column);
        try testing.expectEqual(case.offset, d.offset);
    }
}

test "diagnostic messages" {
    // Every problem has a message, and no two share one, so a log line names
    // the failure rather than a category.
    const problems = [_]Error{
        error.InvalidKey,
        error.InvalidValue,
        error.InvalidCharacter,
        error.InvalidLineEnding,
        error.UnterminatedQuote,
        error.InvalidEscape,
        error.TrailingCharacters,
        error.EntriesFull,
        error.ScratchFull,
    };
    for (problems, 0..) |problem, i| {
        const d: Diagnostics = .{ .offset = 0, .line = 1, .column = 1, .problem = problem };
        const message = d.message();
        try testing.expect(message.len != 0);
        for (problems[0..i]) |earlier| {
            const e: Diagnostics = .{ .offset = 0, .line = 1, .column = 1, .problem = earlier };
            try testing.expect(!mem.eql(u8, message, e.message()));
        }
    }
}

test "caller capacity" {
    var entries: [1]Entry = undefined;
    var scratch: [32]u8 = undefined;

    // The pair that did not fit reports the first byte of its key.
    const full = try expectFailure("a=1\nb=2\n", &entries, &scratch, error.EntriesFull);
    try testing.expectEqual(@as(u32, 2), full.line);
    try testing.expectEqual(@as(u32, 1), full.column);
    try testing.expectEqual(@as(usize, 4), full.offset);

    // Leading separators are not part of the pair.
    const indented = try expectFailure("a=1\n  b=2\n", &entries, &scratch, error.EntriesFull);
    try testing.expectEqual(@as(u32, 2), indented.line);
    try testing.expectEqual(@as(u32, 3), indented.column);
    try testing.expectEqual(@as(usize, 6), indented.offset);

    // A quoted value with no escape needs no scratch at all.
    var few: [2]Entry = undefined;
    var none: [0]u8 = undefined;
    const plain = try expectDoc("a=\"plain\" b=\"\"", &few, &none);
    try testing.expectEqualStrings("plain", plain.get("a").?.value.?);
    try testing.expectEqualStrings("", plain.get("b").?.value.?);

    // The scratch holds the decoded value, and reports the byte being written:
    // the escape's backslash, then a literal byte that does not fit.
    var one: [1]u8 = undefined;
    const escape_full = try expectFailure("a=\"x\\ny\"", &few, &one, error.ScratchFull);
    try testing.expectEqual(@as(u32, 1), escape_full.line);
    try testing.expectEqual(@as(u32, 5), escape_full.column);
    try testing.expectEqual(@as(usize, 4), escape_full.offset);

    var two: [2]u8 = undefined;
    const span_full = try expectFailure("a=\"x\\ny\"", &few, &two, error.ScratchFull);
    try testing.expectEqual(@as(u32, 1), span_full.line);
    try testing.expectEqual(@as(u32, 7), span_full.column);
    try testing.expectEqual(@as(usize, 6), span_full.offset);

    // A decoded UTF-8 sequence reports the backslash when no room is left.
    const unicode_full = try expectFailure("a=\"\\u00e9\"", &few, &none, error.ScratchFull);
    try testing.expectEqual(@as(u32, 1), unicode_full.line);
    try testing.expectEqual(@as(u32, 4), unicode_full.column);
    try testing.expectEqual(@as(usize, 3), unicode_full.offset);

    // scratch of source.len always fits a source full of escapes.
    const source = "a=\"\\n\\t\\u00e9\" b=\"\\uD83D\\uDE00\" c=\"plain\"\n";
    var many: [8]Entry = undefined;
    var exact: [source.len]u8 = undefined;
    const doc = try expectDoc(source, &many, &exact);
    try testing.expectEqualStrings("\n\té", doc.get("a").?.value.?);
    try testing.expectEqualStrings("😀", doc.get("b").?.value.?);
    try testing.expectEqualStrings("plain", doc.get("c").?.value.?);
}

test "the exact scratch size sufficiency holds for a dense escape value" {
    const source = "k=\"\\u0000\\u001f\\u007f\\u0080\\u07ff\\u0800\\uffff\"\n";
    var entries: [1]Entry = undefined;
    var scratch: [source.len]u8 = undefined;
    const doc = try expectDoc(source, &entries, &scratch);
    try testing.expectEqualStrings(
        "\x00\x1f\x7f\xc2\x80\xdf\xbf\xe0\xa0\x80\xef\xbf\xbf",
        doc.get("k").?.value.?,
    );
}

test "lineText" {
    const source = "a=1\r\nb=2\n\nc=\"x\"y";
    try testing.expectEqualStrings("a=1", lineText(source, 1));
    try testing.expectEqualStrings("b=2", lineText(source, 2));
    try testing.expectEqualStrings("", lineText(source, 3));
    try testing.expectEqualStrings("c=\"x\"y", lineText(source, 4));
    try testing.expectEqualStrings("", lineText(source, 5));
    try testing.expectEqualStrings("", lineText(source, 0));

    // The diagnostics and the text agree on the line.
    var entries: [8]Entry = undefined;
    var scratch: [32]u8 = undefined;
    const d = try expectFailure(source, &entries, &scratch, error.TrailingCharacters);
    try testing.expectEqualStrings("c=\"x\"y", lineText(source, d.line));
}

test "a successful parse leaves the caller's diagnostics untouched" {
    // A value no parse would produce, so a write of any field shows up.
    const untouched: Diagnostics = .{
        .offset = std.math.maxInt(usize),
        .line = 0,
        .column = 0,
        .problem = error.ScratchFull,
    };
    var entries: [4]Entry = undefined;
    var scratch: [16]u8 = undefined;
    var diagnostics: Diagnostics = untouched;

    const doc = try parse("a=1\n", &entries, &scratch, .{ .diagnostics = &diagnostics });
    try testing.expectEqualStrings("1", doc.get("a").?.value.?);
    try testing.expectEqual(untouched, diagnostics);

    // A caller that wants no position passes no diagnostics, and still gets
    // the error.
    try testing.expectError(error.InvalidKey, parse("=1", &entries, &scratch, .{}));
}

test "writer output equals hand-composed bytes" {
    const entries = [_]Entry{
        .{ .key = "level", .value = "info" },
        .{ .key = "msg", .value = "hello world" },
        .{ .key = "count", .value = null },
        .{ .key = "empty", .value = "" },
        .{ .key = "quote", .value = "a\"b\\c" },
        .{ .key = "ctrl", .value = "\n\r\t\x00\x01\x1f\x7f" },
        .{ .key = "utf8", .value = "héllo 世界" },
        .{ .key = "equals", .value = "x=y" },
        .{ .key = "slash", .value = "a\\b/c" },
    };
    var buffer: [512]u8 = undefined;
    var w: Io.Writer = .fixed(&buffer);
    try write(&w, &entries);
    try testing.expectEqualStrings(
        "level=info msg=\"hello world\" count empty= " ++
            "quote=\"a\\\"b\\\\c\" ctrl=\"\\n\\r\\t\\u0000\\u0001\\u001f\\u007f\" " ++
            "utf8=\"héllo 世界\" equals=\"x=y\" slash=a\\b/c",
        w.buffered(),
    );

    // `writeEntry` writes one entry with the same bytes and no separator.
    var single: [64]u8 = undefined;
    var one: Io.Writer = .fixed(&single);
    try writeEntry(&one, .{ .key = "k", .value = "v" });
    try testing.expectEqualStrings("k=v", one.buffered());

    // A bare key writes the key alone; an empty value writes `key=`.
    var bare_buf: [16]u8 = undefined;
    var bare: Io.Writer = .fixed(&bare_buf);
    try writeEntry(&bare, .{ .key = "flag", .value = null });
    try testing.expectEqualStrings("flag", bare.buffered());

    var empty_buf: [16]u8 = undefined;
    var empty: Io.Writer = .fixed(&empty_buf);
    try writeEntry(&empty, .{ .key = "k", .value = "" });
    try testing.expectEqualStrings("k=", empty.buffered());

    // An empty entry list writes nothing.
    var none_buf: [8]u8 = undefined;
    var none: Io.Writer = .fixed(&none_buf);
    try write(&none, &.{});
    try testing.expectEqualStrings("", none.buffered());

    // `write` matches `writeEntry` calls joined by one space.
    var joined_buf: [512]u8 = undefined;
    var joined: Io.Writer = .fixed(&joined_buf);
    for (entries, 0..) |entry, i| {
        if (i != 0) try joined.writeByte(' ');
        try writeEntry(&joined, entry);
    }
    var whole_buf: [512]u8 = undefined;
    var whole: Io.Writer = .fixed(&whole_buf);
    try write(&whole, &entries);
    try testing.expectEqualStrings(w.buffered(), joined.buffered());
    try testing.expectEqualStrings(joined.buffered(), whole.buffered());
}

test "value quoting follows the byte rules" {
    // A value with no byte at or below 0x20 and no `=`, `"`, or 0x7f is bare,
    // backslash included.
    const bare_values = [_][]const u8{
        "a\\b",
        "plain",
        "a/b'c",
        "héllo",
        "\x80\xff",
    };
    for (bare_values) |value| {
        var buffer: [64]u8 = undefined;
        var w: Io.Writer = .fixed(&buffer);
        try writeEntry(&w, .{ .key = "k", .value = value });
        try testing.expectStringStartsWith(w.buffered(), "k=");
        try testing.expectEqualStrings(value, w.buffered()[2..]);
    }

    // Each trigger byte forces quotes.
    const quoted_values = [_][]const u8{
        "a b",
        "a\tb",
        "a\nb",
        "a\rb",
        "a=b",
        "a\"b",
        "a\x7fb",
        "a\x00b",
    };
    for (quoted_values) |value| {
        var buffer: [64]u8 = undefined;
        var w: Io.Writer = .fixed(&buffer);
        try writeEntry(&w, .{ .key = "k", .value = value });
        try testing.expectStringStartsWith(w.buffered(), "k=\"");
        try testing.expectStringEndsWith(w.buffered(), "\"");
    }

    // Bytes from 0x80 to 0xff are raw, quoted or not.
    const utf8 = "héllo";
    var buffer: [32]u8 = undefined;
    var w: Io.Writer = .fixed(&buffer);
    try writeEntry(&w, .{ .key = "k", .value = utf8 });
    try testing.expectEqualStrings("k=héllo", w.buffered());

    var spaced: [32]u8 = undefined;
    var ws: Io.Writer = .fixed(&spaced);
    try writeEntry(&ws, .{ .key = "k", .value = "hé llo" });
    try testing.expectEqualStrings("k=\"hé llo\"", ws.buffered());
}

test "writer invalid key leaves the buffer empty" {
    const bad_keys = [_][]const u8{
        "",
        "a b",
        "a=b",
        "a\"b",
        "a\tb",
        "a\nb",
        "a\x01b",
        "a\x7fb",
    };
    for (bad_keys) |key| {
        var buffer: [32]u8 = undefined;
        var w: Io.Writer = .fixed(&buffer);
        try testing.expectError(error.InvalidKey, writeEntry(&w, .{
            .key = key,
            .value = "v",
        }));
        try testing.expectEqual(@as(usize, 0), w.end);

        var list_buffer: [32]u8 = undefined;
        var list: Io.Writer = .fixed(&list_buffer);
        const entries = [_]Entry{
            .{ .key = "ok", .value = "1" },
            .{ .key = key, .value = "v" },
        };
        try testing.expectError(error.InvalidKey, write(&list, &entries));
        try testing.expectEqual(@as(usize, 0), list.end);
    }

    // A valid key still writes.
    var buffer: [32]u8 = undefined;
    var w: Io.Writer = .fixed(&buffer);
    try writeEntry(&w, .{ .key = "a\\b\x80", .value = "v" });
    try testing.expectEqualStrings("a\\b\x80=v", w.buffered());
}

test "parse write round-trip" {
    const source =
        \\level=info msg="connection accepted" active empty= count=2
        \\path=a\b quoted="say \"hi\"" tab="a\tb" uni="héllo 世界"
        \\
    ;
    var entries: [16]Entry = undefined;
    var scratch: [source.len]u8 = undefined;
    const parsed = try expectDoc(source, &entries, &scratch);

    var line_buf: [512]u8 = undefined;
    var w: Io.Writer = .fixed(&line_buf);
    try write(&w, parsed.entries);
    const line = w.buffered();

    // The written line parses back to the same keys and values, including
    // null bare keys and empty values.
    var again: [16]Entry = undefined;
    var again_scratch: [512]u8 = undefined;
    const reparsed = try expectDoc(line, &again, &again_scratch);
    try testing.expectEqual(parsed.entries.len, reparsed.entries.len);
    for (parsed.entries, reparsed.entries) |want, got| {
        try testing.expectEqualStrings(want.key, got.key);
        try testing.expectEqual(want.value == null, got.value == null);
        if (want.value) |value| {
            try testing.expectEqualStrings(value, got.value.?);
        }
    }

    // Every byte value round-trips through `write` and `parse`.
    const values = [_][]const u8{
        "",
        "plain",
        "with space",
        "with=equals",
        "with\"quote",
        "with\\backslash",
        "with\nnewline",
        "with\rcr",
        "with\ttab",
        "with\x00nul",
        "with\x1funit",
        "with\x7fdel",
        "héllo 世界 😀",
        "\x80\xff",
    };
    for (values) |value| {
        var entry_buf: [128]u8 = undefined;
        var ew: Io.Writer = .fixed(&entry_buf);
        try writeEntry(&ew, .{ .key = "k", .value = value });
        const encoded = ew.buffered();

        var parsed_entries: [2]Entry = undefined;
        var parsed_scratch: [128]u8 = undefined;
        const round = try expectDoc(encoded, &parsed_entries, &parsed_scratch);
        try testing.expectEqual(@as(usize, 1), round.entries.len);
        try testing.expectEqualStrings("k", round.entries[0].key);
        try testing.expectEqualStrings(value, round.entries[0].value.?);
    }
}

/// The largest source the fuzz test hands to `parse`. Its scratch is the same
/// size because a decoded value is never longer than the text it came from.
const fuzz_bytes = 192;

test "fuzz: any bytes parse or diagnose, never panic" {
    try testing.fuzz({}, fuzzAny, .{
        .corpus = &.{
            "a=1\n",
            "level=info msg=\"connection accepted\" active\n",
            "a=\"one two\" b=\"x=y\" c=\"\"\n",
            "a=\"\\n\\t\\u00e9\" b=\"\\uD83D\\uDE00\"\n",
            "a=1\r\nb=2\r\n\r\nc=3\r\n",
            "a=\"line\nbreak\"\n",
            "=1",
            "a=b=c",
            "a=\"x\"y",
            "a=\"\\q\"",
            "a=1\rb=2",
            "a=\"\\uD83D\"",
            "a=b\x01 k=\x7f",
        },
    });
}

fn fuzzAny(_: void, smith: *testing.Smith) anyerror!void {
    var bytes: [fuzz_bytes]u8 = undefined;
    smith.bytes(&bytes);
    try checkParse(&bytes);

    // Map the same bytes onto the grammar's own alphabet, so keys, quoting,
    // escapes, and line endings are reached instead of stopping at the first
    // invalid key byte.
    const alphabet = "abK_=1 \t\n\r\"'\\/ufAD0\x00\x7f\xff";
    for (&bytes) |*byte| byte.* = alphabet[byte.* % alphabet.len];
    try checkParse(&bytes);
}

/// What any input must keep: no panic, every slice inside the buffer it came
/// from, diagnostics that agree with the returned error, and a write-parse
/// round trip that preserves every key and value.
fn checkParse(source: []const u8) !void {
    assert(source.len <= fuzz_bytes);
    var entries: [16]Entry = undefined;
    var scratch: [fuzz_bytes]u8 = undefined;
    var diagnostics: Diagnostics = undefined;
    if (parse(source, &entries, &scratch, .{ .diagnostics = &diagnostics })) |doc| {
        for (doc.entries) |entry| {
            try testing.expect(within(source, entry.key));
            try testing.expect(validKey(entry.key));
            if (entry.value) |value| {
                try testing.expect(within(source, value) or within(&scratch, value));
            }
        }
        if (doc.entries.len != 0) {
            const last = doc.entries[doc.entries.len - 1];
            try testing.expectEqualStrings(last.key, doc.get(last.key).?.key);
            try testing.expectEqual(last.value == null, doc.get(last.key).?.value == null);
        }

        // The written form of a parsed record parses back to the same keys
        // and values, including null bare keys and empty values.
        var line_buf: [fuzz_bytes * 8 + 64]u8 = undefined;
        var w: Io.Writer = .fixed(&line_buf);
        try write(&w, doc.entries);
        const line = w.buffered();

        var again: [16]Entry = undefined;
        var again_scratch: [fuzz_bytes * 8 + 64]u8 = undefined;
        const reparsed = try parse(line, &again, &again_scratch, .{});
        try testing.expectEqual(doc.entries.len, reparsed.entries.len);
        for (doc.entries, reparsed.entries) |want, got| {
            try testing.expectEqualStrings(want.key, got.key);
            try testing.expectEqual(want.value == null, got.value == null);
            if (want.value) |value| {
                try testing.expectEqualStrings(value, got.value.?);
            }
        }
    } else |problem| {
        // The error union and the struct report the same failure.
        try testing.expectEqual(problem, diagnostics.problem);
        try testing.expect(diagnostics.offset <= source.len);
        try testing.expect(diagnostics.line >= 1);
        try testing.expect(diagnostics.column >= 1);
        try testing.expect(diagnostics.column <= diagnostics.offset + 1);
        _ = lineText(source, diagnostics.line);
    }
}

fn within(buf: []const u8, slice: []const u8) bool {
    if (slice.len == 0) return true;
    const start = @intFromPtr(buf.ptr);
    const at = @intFromPtr(slice.ptr);
    return at >= start and at + slice.len <= start + buf.len;
}

/// Parse `source` and require a document, printing the diagnostics when the
/// requirement fails.
fn expectDoc(source: []const u8, entries: []Entry, scratch: []u8) !Doc {
    var diagnostics: Diagnostics = undefined;
    return parse(source, entries, scratch, .{ .diagnostics = &diagnostics }) catch {
        print("\nlogfmt: {s} at line {d}, column {d}, offset {d}\n", .{
            diagnostics.message(),
            diagnostics.line,
            diagnostics.column,
            diagnostics.offset,
        });
        return error.UnexpectedDiagnostic;
    };
}

/// Parse `source` with fresh buffers and require the failure `want`.
fn expectParseError(source: []const u8, want: Error) !void {
    var entries: [8]Entry = undefined;
    var scratch: [64]u8 = undefined;
    try testing.expectError(want, parse(source, &entries, &scratch, .{}));
}

/// Parse `source` and require the failure `want`, returning the diagnostics
/// the caller's struct received.
fn expectFailure(
    source: []const u8,
    entries: []Entry,
    scratch: []u8,
    want: Error,
) !Diagnostics {
    var diagnostics: Diagnostics = undefined;
    try testing.expectError(
        want,
        parse(source, entries, scratch, .{ .diagnostics = &diagnostics }),
    );
    try testing.expectEqual(want, diagnostics.problem);
    return diagnostics;
}

test {
    testing.refAllDecls(@This());
}
