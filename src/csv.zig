//! Comma-separated values: RFC 4180 quoting with a configurable delimiter, a
//! strict scanner, and a matching writer.
//!
//! CSV is the format RFC 4180 describes: records of fields separated by a
//! delimiter, with double quotes around any field that carries one. Real
//! files vary, so the grammar below is the whole contract. A source either
//! parses into fields or reports the byte, line, and column that do not fit.
//! Nothing here guesses at a header or a column count: the caller decides
//! what a record means, and the library only turns bytes into the fields they
//! name.
//!
//! - Records are separated by CRLF or LF outside quotes, and one source may
//!   mix both forms. A lone CR outside quotes, not followed by LF, is
//!   `error.InvalidLineEnding`. The end of the source terminates the last
//!   record, a final CRLF or LF does not create an extra empty record, and an
//!   empty source has zero records.
//! - Fields are separated by `Options.delimiter`, a comma by default. Spaces
//!   and tabs are part of a field and are never trimmed. A line terminator
//!   with no bytes before it is a record with one empty bare field. `a,b` is
//!   two fields, `a,` is two fields with an empty second, and `,a` starts
//!   with an empty field.
//! - A bare field runs to the next delimiter, CR, LF, or the end of the
//!   source. A `"` inside a bare field is `error.UnexpectedQuote`.
//! - An escaped field starts with `"`. Inside the quotes, every byte other
//!   than `"` is data, including the delimiter, CR, LF, and non-ASCII bytes.
//!   Bytes are opaque and no UTF-8 validation runs. CR and LF inside quotes
//!   count toward the line and column of a later diagnostic. `""` decodes to
//!   one `"` in scratch, and a single `"` closes the field. After the closing
//!   quote, the next byte must be the delimiter, CR, LF, or the end of the
//!   source; any other byte, including a space, is
//!   `error.TrailingCharacters`. The end of the source inside quotes is
//!   `error.UnterminatedQuote`, reported at the opening quote.
//! - A bare field, and an escaped field with no doubled quote, is a slice of
//!   the source. An escaped field with a doubled quote is decoded into the
//!   caller's scratch buffer, and decoding only shrinks it.
//! - The reader enforces no column count and treats no record as a header.
//!   Both are the caller's policy.
//!
//! Nothing is allocated. `Reader` writes a record into a caller-owned field
//! buffer and reuses a scratch buffer for every record. `parse` runs the same
//! scanner with the field buffer and scratch cursor advancing past each
//! record, so every slice stays valid while the source, scratch, and arrays
//! live. A capacity that is too small is an error, not a growth and not a
//! panic: `error.FieldsFull`, `error.RecordsFull`, or `error.ScratchFull`.
//!
//! `writeField` and `writeRecord` are the inverse. A field is quoted when it
//! is empty or holds the delimiter, `"`, CR, or LF; inside the quotes a `"`
//! is doubled, and every other byte is written raw. `writeRecord` puts the
//! delimiter between fields and `Options.line_ending` after the last one.
//!
//! A failure fills `Options.diagnostics` with a `Diagnostics` value and
//! leaves it untouched on success. The offset is a byte offset into the
//! original source, the line is 1-based and counted at every LF byte, and the
//! column is 1-based and counted in bytes from the byte after the last LF.
//! `lineText` returns the bytes of a line for a message or a log line.

const std = @import("std");
const assert = std.debug.assert;
const print = std.debug.print;
const Io = std.Io;
const mem = std.mem;
const testing = std.testing;

/// How a field was written in the source.
pub const Quote = enum {
    /// No quotes around the field.
    bare,
    /// Double quotes around the field. Its bytes are decoded.
    quoted,
};

/// One decoded field.
pub const Field = struct {
    /// The field's bytes, with the outer quotes removed and each doubled
    /// quote decoded to one `"`. A bare field, and a quoted field with no
    /// doubled quote, points into the source; a quoted field with a doubled
    /// quote points into scratch. `Reader.next` keeps it valid until the next
    /// call to `next`; `parse` keeps it valid while the source and scratch
    /// live.
    bytes: []const u8,
    /// Whether the field was written in double quotes.
    quote: Quote,
};

/// The record terminator `writeRecord` writes.
pub const LineEnding = enum {
    /// CRLF, the RFC 4180 ending. The reader accepts CRLF and LF either way.
    crlf,
    /// LF. The reader accepts CRLF and LF either way.
    lf,
};

/// Why a parse or write stopped.
pub const Error = error{
    /// A `"` appears inside a field that does not start with one. The
    /// diagnostic offset is the quote.
    UnexpectedQuote,
    /// A quoted field reaches the end of the source with no closing quote.
    /// The diagnostic offset is the opening quote.
    UnterminatedQuote,
    /// A closing quote is followed by a byte other than the delimiter, a line
    /// terminator, or the end of the source. The diagnostic offset is that
    /// byte.
    TrailingCharacters,
    /// A CR outside quotes is not followed by LF. The diagnostic offset is
    /// the CR.
    InvalidLineEnding,
    /// The delimiter is `"`, CR, or LF. The diagnostic offset is 0.
    InvalidDelimiter,
    /// The caller's field array is full. The diagnostic offset is the first
    /// byte of the field that did not fit.
    FieldsFull,
    /// The caller's record array is full. The diagnostic offset is the first
    /// byte of the record that did not fit.
    RecordsFull,
    /// The caller's scratch buffer is full. The diagnostic offset is the
    /// opening quote of the field whose decoded bytes did not fit.
    ScratchFull,
};

/// Where an operation stopped, and why. A failed call fills every field
/// before it returns the error, and a successful call writes nothing.
pub const Diagnostics = struct {
    /// Byte offset into the original source. For `FieldsFull`, `RecordsFull`,
    /// and `ScratchFull` this is the first byte of the field or record that
    /// did not fit. For `InvalidDelimiter` it is 0.
    offset: usize,
    /// The 1-based line of `offset`, counted at every LF byte in the source.
    line: u32,
    /// The 1-based byte column of `offset`, counted from the byte after the
    /// last LF before it. A CR before an LF counts like any other byte.
    column: u32,
    /// The failure.
    problem: Error,

    /// The problem in a few words, for a log line.
    pub fn message(self: Diagnostics) []const u8 {
        return switch (self.problem) {
            error.UnexpectedQuote => "quote inside a bare field",
            error.UnterminatedQuote => "unterminated quoted field",
            error.TrailingCharacters => "characters after a quoted field",
            error.InvalidLineEnding => "carriage return without a line feed",
            error.InvalidDelimiter => "invalid delimiter",
            error.FieldsFull => "no room for another field",
            error.RecordsFull => "no room for another record",
            error.ScratchFull => "scratch buffer full",
        };
    }
};

/// Options for `Reader`, `parse`, `writeField`, and `writeRecord`.
// ast-grep-ignore: public-struct-field-default -- options bag: call sites override one knob
pub const Options = struct {
    /// The field separator, a comma by default. `"`, CR, and LF are rejected
    /// with `error.InvalidDelimiter`; every other byte is valid.
    delimiter: u8 = ',',
    /// The record terminator `writeRecord` writes. Parsing accepts CRLF and
    /// LF regardless of this setting.
    line_ending: LineEnding = .crlf,
    /// Filled on failure. Untouched when the call succeeds.
    diagnostics: ?*Diagnostics = null,
};

/// One record: its fields in source order.
pub const Record = struct {
    /// A slice of the caller's field array.
    fields: []Field,
};

/// A parsed source: every record in file order.
pub const Doc = struct {
    /// A slice of the caller's record array.
    records: []Record,
};

/// A streaming scanner over one source.
///
/// `next` returns the next record as a slice of the caller's field buffer,
/// or null at the end of the source. Field bytes point into the source or
/// into the scratch buffer. The returned slice and the scratch bytes stay
/// valid only until the next call to `next`, which rewinds scratch and
/// reuses the field buffer. Bytes that point into the source stay valid
/// while the source lives.
pub const Reader = struct {
    /// The bytes to scan.
    source: []const u8,
    /// The field buffer `next` fills for each record.
    fields: []Field,
    /// The buffer for decoded quoted fields, rewound for each record.
    scratch: []u8,
    /// The delimiter and the diagnostics pointer. `line_ending` is unused.
    options: Options,
    /// The next byte to read. Between calls it is the start of the next
    /// record or the end of the source.
    pos: usize,
    /// The number of fields in the last record returned.
    count: usize,
    /// The bytes of scratch used by the last record returned.
    scratch_written: usize,

    /// A reader over `source` that fills `fields` one record at a time and
    /// keeps decoded fields in `scratch`.
    ///
    /// The delimiter is validated by `next`, which returns
    /// `error.InvalidDelimiter` when it is `"`, CR, or LF.
    pub fn init(
        source: []const u8,
        fields: []Field,
        scratch: []u8,
        options: Options,
    ) Reader {
        return .{
            .source = source,
            .fields = fields,
            .scratch = scratch,
            .options = options,
            .pos = 0,
            .count = 0,
            .scratch_written = 0,
        };
    }

    /// Scan the next record into `fields` and return its fields, or null at
    /// the end of the source.
    ///
    /// The returned slice points into `fields` and is reused by the next
    /// record. Each field's bytes point into `source`, or into `scratch` when
    /// the field was quoted and held a doubled quote. The slice, and the
    /// bytes of a field in `scratch`, stay valid only until the next call to
    /// `next`, which rewinds `scratch`. Bytes in `source` stay valid while
    /// `source` lives.
    ///
    /// Returns `error.FieldsFull` at the start of a field that does not fit
    /// `fields`, `error.ScratchFull` at the opening quote of a field whose
    /// decoded bytes do not fit `scratch`, and a syntax error at the byte
    /// that caused it. `error.InvalidDelimiter` is reported at offset 0
    /// before anything is read. After any error, stop: the fields written so
    /// far are not part of a record.
    pub fn next(self: *Reader) Error!?[]const Field {
        if (!validDelimiter(self.options.delimiter)) {
            return failAt(self.options.diagnostics, self.source, 0, error.InvalidDelimiter);
        }
        self.scratch_written = 0;
        self.count = 0;
        if (self.pos >= self.source.len) return null;
        while (true) {
            const field_start = self.pos;
            if (self.count == self.fields.len) {
                return self.fail(error.FieldsFull, field_start);
            }
            const field = try self.scanField();
            self.fields[self.count] = field;
            self.count += 1;
            if (self.pos >= self.source.len) return self.fields[0..self.count];
            const byte = self.source[self.pos];
            if (byte == self.options.delimiter) {
                self.pos += 1;
                continue;
            }
            if (byte == '\r') {
                if (self.pos + 1 >= self.source.len or
                    self.source[self.pos + 1] != '\n')
                {
                    return self.fail(error.InvalidLineEnding, self.pos);
                }
                self.pos += 2;
                return self.fields[0..self.count];
            }
            assert(byte == '\n');
            self.pos += 1;
            return self.fields[0..self.count];
        }
    }

    /// One field at `pos`. The first byte decides: a quote starts an escaped
    /// field, and any other byte starts a bare one. A field that starts at
    /// the end of the source is empty, which is the field a trailing
    /// delimiter names.
    fn scanField(self: *Reader) Error!Field {
        if (self.pos >= self.source.len) {
            return .{ .bytes = self.source[self.pos..self.pos], .quote = .bare };
        }
        const byte = self.source[self.pos];
        if (byte == '"') return self.escaped();
        const start = self.pos;
        var i = start;
        while (i < self.source.len) : (i += 1) {
            const current = self.source[i];
            if (current == self.options.delimiter or current == '\r' or current == '\n') break;
            if (current == '"') return self.fail(error.UnexpectedQuote, i);
        }
        self.pos = i;
        return .{ .bytes = self.source[start..i], .quote = .bare };
    }

    /// A quoted field, opened at `pos`. The scan finds the closing quote and
    /// counts doubled quotes; a field with none borrows the source, and one
    /// with a doubled quote decodes into scratch in a second pass.
    fn escaped(self: *Reader) Error!Field {
        const open = self.pos;
        var i = open + 1;
        var doubles: usize = 0;
        while (true) {
            if (i >= self.source.len) return self.fail(error.UnterminatedQuote, open);
            if (self.source[i] != '"') {
                i += 1;
                continue;
            }
            if (i + 1 < self.source.len and self.source[i + 1] == '"') {
                doubles += 1;
                i += 2;
                continue;
            }
            break;
        }
        const close = i;
        self.pos = close + 1;
        if (self.pos < self.source.len) {
            const after = self.source[self.pos];
            if (after != self.options.delimiter and after != '\r' and after != '\n') {
                return self.fail(error.TrailingCharacters, self.pos);
            }
        }
        if (doubles == 0) {
            return .{ .bytes = self.source[open + 1 .. close], .quote = .quoted };
        }
        const start = self.scratch_written;
        const decoded_len = close - (open + 1) - doubles;
        if (decoded_len > self.scratch.len - start) {
            return self.fail(error.ScratchFull, open);
        }
        var out = start;
        var read = open + 1;
        while (read < close) {
            if (self.source[read] == '"') {
                self.scratch[out] = '"';
                read += 2;
            } else {
                self.scratch[out] = self.source[read];
                read += 1;
            }
            out += 1;
        }
        assert(out == start + decoded_len);
        self.scratch_written = out;
        return .{ .bytes = self.scratch[start..out], .quote = .quoted };
    }

    fn fail(self: *Reader, problem: Error, offset: usize) Error {
        return failAt(self.options.diagnostics, self.source, offset, problem);
    }
};

/// Parse `source` into `fields` and `records`, with decoded quoted fields in
/// `scratch`.
///
/// This is `Reader` in a loop: it runs the same scanner, with the field
/// buffer and the scratch cursor advancing past each record instead of
/// reusing both. Every record's fields fill `fields` in source order, and
/// each entry of `records` is a slice of `fields`. A bare field, and a
/// quoted field with no doubled quote, points into `source`; a quoted field
/// with a doubled quote points into `scratch`. `source.len` bytes of scratch
/// always suffice, because decoding only shrinks a field. All of it stays
/// valid while `source`, `scratch`, and the two arrays live.
///
/// Nothing is allocated. A capacity that is too small is an error:
/// `parse` validates the delimiter first and returns `error.InvalidDelimiter`
/// at offset 0 when it is `"`, CR, or LF. At the start of each record it
/// returns `error.RecordsFull` when `records` is full, and the reader returns
/// `error.FieldsFull` at the start of a field that does not fit `fields`.
/// `error.ScratchFull` reports the opening quote of a decoded field that does
/// not fit `scratch`. Every failure fills `Options.diagnostics` when the
/// caller set it; a successful parse leaves it untouched.
pub fn parse(
    source: []const u8,
    fields: []Field,
    records: []Record,
    scratch: []u8,
    options: Options,
) Error!Doc {
    if (!validDelimiter(options.delimiter)) {
        return failAt(options.diagnostics, source, 0, error.InvalidDelimiter);
    }
    var reader: Reader = .init(source, fields, scratch, options);
    var records_written: usize = 0;
    var fields_written: usize = 0;
    var scratch_used: usize = 0;
    while (reader.pos < source.len) {
        const record_start = reader.pos;
        if (records_written == records.len) {
            return failAt(options.diagnostics, source, record_start, error.RecordsFull);
        }
        reader.fields = fields[fields_written..];
        reader.scratch = scratch[scratch_used..];
        const row = try reader.next() orelse break;
        const count = row.len;
        records[records_written] = .{ .fields = fields[fields_written..][0..count] };
        records_written += 1;
        fields_written += count;
        scratch_used += reader.scratch_written;
    }
    return .{ .records = records[0..records_written] };
}

/// Write one field to `w` as CSV.
///
/// The delimiter is validated first: `"`, CR, and LF return
/// `error.InvalidDelimiter` with nothing written. A field is quoted when it
/// is empty or holds the delimiter, `"`, CR, or LF. Inside the quotes a `"`
/// becomes `""`, and every other byte, including CR, LF, and non-ASCII bytes,
/// is written unchanged. A field that needs no quote is written as is, so a
/// field with spaces or tabs stays bare.
pub fn writeField(
    w: *Io.Writer,
    bytes: []const u8,
    options: Options,
) (Error || Io.Writer.Error)!void {
    if (!validDelimiter(options.delimiter)) {
        return failAt(options.diagnostics, "", 0, error.InvalidDelimiter);
    }
    if (!needsQuote(bytes, options.delimiter)) return w.writeAll(bytes);
    try w.writeByte('"');
    var rest = bytes;
    while (mem.findScalar(u8, rest, '"')) |at| {
        try w.writeAll(rest[0..at]);
        try w.writeAll("\"\"");
        rest = rest[at + 1 ..];
    }
    try w.writeAll(rest);
    try w.writeByte('"');
}

/// Write one record to `w`: each field through `writeField`, with
/// `options.delimiter` between fields and `options.line_ending` after the
/// last one.
///
/// The delimiter is validated before anything is written, including when
/// `fields` is empty. A record with zero fields writes only the line ending,
/// because the grammar has no zero-field record; that line reads back as one
/// empty bare field. A failed write may leave a prefix of the record in `w`.
pub fn writeRecord(
    w: *Io.Writer,
    fields: []const []const u8,
    options: Options,
) (Error || Io.Writer.Error)!void {
    if (!validDelimiter(options.delimiter)) {
        return failAt(options.diagnostics, "", 0, error.InvalidDelimiter);
    }
    for (fields, 0..) |field, i| {
        if (i != 0) try w.writeByte(options.delimiter);
        try writeField(w, field, options);
    }
    try w.writeAll(switch (options.line_ending) {
        .crlf => "\r\n",
        .lf => "\n",
    });
}

/// The bytes of 1-based `line`, without the line terminator and without a CR
/// before the LF. Lines are counted at every LF byte, so a CRLF file and an
/// LF file with the same records give the same line text. The result is empty
/// when `line` is past the last line or is 0. Use it to show the diagnostics
/// for a failed parse beside the text that caused them.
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

/// Whether `byte` can separate fields: anything but a quote, CR, or LF.
fn validDelimiter(byte: u8) bool {
    return byte != '"' and byte != '\r' and byte != '\n';
}

/// Whether `bytes` must be written inside quotes: an empty field, or one with
/// the delimiter, a quote, CR, or LF.
fn needsQuote(bytes: []const u8, delimiter: u8) bool {
    if (bytes.len == 0) return true;
    for (bytes) |byte| {
        if (byte == delimiter or byte == '"' or byte == '\r' or byte == '\n') return true;
    }
    return false;
}

/// Fill `diagnostics` with the position and the cause of a failure at
/// `offset`.
fn noteError(
    diagnostics: *Diagnostics,
    source: []const u8,
    offset: usize,
    problem: Error,
) void {
    assert(offset <= source.len);
    const before = source[0..offset];
    const line_start = if (mem.findScalarLast(u8, before, '\n')) |nl| nl + 1 else 0;
    diagnostics.* = .{
        .offset = offset,
        .line = @intCast(1 + mem.count(u8, before, "\n")),
        .column = @intCast(offset - line_start + 1),
        .problem = problem,
    };
}

fn failAt(
    diagnostics: ?*Diagnostics,
    source: []const u8,
    offset: usize,
    problem: Error,
) Error {
    @branchHint(.cold);
    if (diagnostics) |d| noteError(d, source, offset, problem);
    return problem;
}

const Row = []const []const u8;

fn expectRows(source: []const u8, want: []const Row) !void {
    var fields: [64]Field = undefined;
    var records: [32]Record = undefined;
    var scratch: [256]u8 = undefined;
    var diagnostics: Diagnostics = undefined;
    const doc = parse(source, &fields, &records, &scratch, .{
        .diagnostics = &diagnostics,
    }) catch {
        print("\ncsv: {s} at line {d}, column {d}, offset {d}\n", .{
            diagnostics.message(),
            diagnostics.line,
            diagnostics.column,
            diagnostics.offset,
        });
        return error.UnexpectedDiagnostic;
    };
    try testing.expectEqual(want.len, doc.records.len);
    for (want, doc.records) |want_record, record| {
        try testing.expectEqual(want_record.len, record.fields.len);
        for (want_record, record.fields) |want_field, field| {
            try testing.expectEqualStrings(want_field, field.bytes);
        }
    }
}

fn expectFailure(
    source: []const u8,
    fields: []Field,
    records: []Record,
    scratch: []u8,
    options: Options,
    want: Error,
) !Diagnostics {
    var diagnostics: Diagnostics = undefined;
    var with_diagnostics: Options = options;
    with_diagnostics.diagnostics = &diagnostics;
    try testing.expectError(
        want,
        parse(source, fields, records, scratch, with_diagnostics),
    );
    try testing.expectEqual(want, diagnostics.problem);
    return diagnostics;
}

test parse {
    const Case = struct {
        source: []const u8,
        records: []const Row,
    };
    const cases = [_]Case{
        // An empty source has no records.
        .{ .source = "", .records = &.{} },
        // A single bare field, and a final terminator with no phantom record.
        .{ .source = "a", .records = &.{&.{"a"}} },
        .{ .source = "a\r\n", .records = &.{&.{"a"}} },
        .{ .source = "a\n", .records = &.{&.{"a"}} },
        // CRLF, LF, and a source that mixes both.
        .{
            .source = "a,b\r\nc,d\r\n",
            .records = &.{ &.{ "a", "b" }, &.{ "c", "d" } },
        },
        .{
            .source = "a,b\nc,d\n",
            .records = &.{ &.{ "a", "b" }, &.{ "c", "d" } },
        },
        .{
            .source = "a,b\r\nc,d\ne,f",
            .records = &.{
                &.{ "a", "b" },
                &.{ "c", "d" },
                &.{ "e", "f" },
            },
        },
        // A blank line is a record with one empty bare field, and a final
        // terminator adds no record after it.
        .{ .source = "\n", .records = &.{&.{""}} },
        .{ .source = "\r\n", .records = &.{&.{""}} },
        .{
            .source = "a\n\nb\n",
            .records = &.{ &.{"a"}, &.{""}, &.{"b"} },
        },
        .{ .source = "a\n\n", .records = &.{ &.{"a"}, &.{""} } },
        // Leading, trailing, and repeated delimiters keep the empty fields.
        .{ .source = "a,b", .records = &.{&.{ "a", "b" }} },
        .{ .source = "a,", .records = &.{&.{ "a", "" }} },
        .{ .source = ",a", .records = &.{&.{ "", "a" }} },
        .{ .source = ",,", .records = &.{&.{ "", "", "" }} },
        .{ .source = "a,,b", .records = &.{&.{ "a", "", "b" }} },
        // Spaces and tabs are part of a field and are never trimmed.
        .{ .source = " a ,\tb\t", .records = &.{&.{ " a ", "\tb\t" }} },
        .{ .source = "a b\tc,d", .records = &.{&.{ "a b\tc", "d" }} },
        // Quoting: a delimiter inside quotes, doubled quotes, empty quotes.
        .{ .source = "\"a,b\",c", .records = &.{&.{ "a,b", "c" }} },
        .{ .source = "\"a\"\"b\",c", .records = &.{&.{ "a\"b", "c" }} },
        .{ .source = "\"\"\"\"", .records = &.{&.{"\""}} },
        .{ .source = "\"a\"\"\"", .records = &.{&.{"a\""}} },
        .{ .source = "\"\",x", .records = &.{&.{ "", "x" }} },
        .{ .source = "\" a \"", .records = &.{&.{" a "}} },
        // Embedded LF, CRLF, and lone CR inside quotes are data, kept byte
        // for byte, and a record after them starts on the right line.
        .{ .source = "\"a\nb\",c", .records = &.{&.{ "a\nb", "c" }} },
        .{
            .source = "\"a\r\nb\",c\r\nd",
            .records = &.{ &.{ "a\r\nb", "c" }, &.{"d"} },
        },
        .{ .source = "\"a\rb\",c", .records = &.{&.{ "a\rb", "c" }} },
        // Non-ASCII and NUL bytes are opaque, inside and outside quotes.
        .{
            .source = "h\xc3\xa9llo,\"\xff\x00\"",
            .records = &.{&.{ "h\xc3\xa9llo", "\xff\x00" }},
        },
        // A quoted field at the end of the source with no terminator.
        .{ .source = "\"x\"", .records = &.{&.{"x"}} },
    };
    for (cases) |case| try expectRows(case.source, case.records);
}

test "quote form and slice origin" {
    const source = "\"plain\",bare,\"\"\"q\"\"\",\"a\"\"b\"";
    var fields: [8]Field = undefined;
    var records: [4]Record = undefined;
    var scratch: [32]u8 = undefined;
    const doc = try parse(source, &fields, &records, &scratch, .{});
    try testing.expectEqual(@as(usize, 1), doc.records.len);
    const row = doc.records[0].fields;
    try testing.expectEqual(@as(usize, 4), row.len);

    // A quoted field without doubled quotes and a bare field borrow the
    // source.
    try testing.expectEqual(Quote.quoted, row[0].quote);
    try testing.expectEqualStrings("plain", row[0].bytes);
    try testing.expectEqual(
        @intFromPtr(source[1..].ptr),
        @intFromPtr(row[0].bytes.ptr),
    );
    try testing.expectEqual(Quote.bare, row[1].quote);
    try testing.expectEqualStrings("bare", row[1].bytes);
    const bare_at = mem.find(u8, source, "bare").?;
    try testing.expectEqual(
        @intFromPtr(source[bare_at..].ptr),
        @intFromPtr(row[1].bytes.ptr),
    );

    // A quoted field with a doubled quote decodes into scratch.
    try testing.expectEqual(Quote.quoted, row[2].quote);
    try testing.expectEqualStrings("\"q\"", row[2].bytes);
    try testing.expect(within(&scratch, row[2].bytes));
    try testing.expect(!within(source, row[2].bytes));
    try testing.expectEqual(Quote.quoted, row[3].quote);
    try testing.expectEqualStrings("a\"b", row[3].bytes);
    try testing.expect(within(&scratch, row[3].bytes));
    try testing.expect(!within(source, row[3].bytes));
    try testing.expectEqual(@intFromPtr(&scratch[3]), @intFromPtr(row[3].bytes.ptr));

    // An empty quoted field has no doubled quote, so it stays a slice of the
    // source at the byte after the opening quote.
    const empty_source = "\"\",x";
    var empty_fields: [4]Field = undefined;
    var empty_records: [2]Record = undefined;
    const empty = try parse(empty_source, &empty_fields, &empty_records, &scratch, .{});
    const empty_field = empty.records[0].fields[0];
    try testing.expectEqual(Quote.quoted, empty_field.quote);
    try testing.expectEqual(@as(usize, 0), empty_field.bytes.len);
    try testing.expectEqual(
        @intFromPtr(empty_source[1..].ptr),
        @intFromPtr(empty_field.bytes.ptr),
    );
    try testing.expectEqual(Quote.bare, empty.records[0].fields[1].quote);
}

test "configurable delimiter" {
    var fields: [8]Field = undefined;
    var records: [4]Record = undefined;
    var scratch: [32]u8 = undefined;

    const semi = try parse(
        "a;b;\"c;d\"; e\nf;g",
        &fields,
        &records,
        &scratch,
        .{ .delimiter = ';' },
    );
    try testing.expectEqual(@as(usize, 2), semi.records.len);
    try testing.expectEqual(@as(usize, 4), semi.records[0].fields.len);
    try testing.expectEqualStrings("a", semi.records[0].fields[0].bytes);
    try testing.expectEqualStrings("b", semi.records[0].fields[1].bytes);
    try testing.expectEqualStrings("c;d", semi.records[0].fields[2].bytes);
    try testing.expectEqualStrings(" e", semi.records[0].fields[3].bytes);
    try testing.expectEqualStrings("f", semi.records[1].fields[0].bytes);
    try testing.expectEqualStrings("g", semi.records[1].fields[1].bytes);

    // With a semicolon delimiter, a comma is an ordinary byte.
    const comma = try parse("a,b;c", &fields, &records, &scratch, .{ .delimiter = ';' });
    try testing.expectEqual(@as(usize, 2), comma.records[0].fields.len);
    try testing.expectEqualStrings("a,b", comma.records[0].fields[0].bytes);
    try testing.expectEqualStrings("c", comma.records[0].fields[1].bytes);

    // A tab delimiter.
    const tab = try parse(
        "a\tb\t\"c\td\"\n",
        &fields,
        &records,
        &scratch,
        .{ .delimiter = '\t' },
    );
    try testing.expectEqual(@as(usize, 3), tab.records[0].fields.len);
    try testing.expectEqualStrings("a", tab.records[0].fields[0].bytes);
    try testing.expectEqualStrings("b", tab.records[0].fields[1].bytes);
    try testing.expectEqualStrings("c\td", tab.records[0].fields[2].bytes);

    // A comma inside quotes is data when the delimiter is a semicolon.
    const quoted = try parse(
        "\"a,b\";c",
        &fields,
        &records,
        &scratch,
        .{ .delimiter = ';' },
    );
    try testing.expectEqual(@as(usize, 2), quoted.records[0].fields.len);
    try testing.expectEqualStrings("a,b", quoted.records[0].fields[0].bytes);
    try testing.expectEqualStrings("c", quoted.records[0].fields[1].bytes);
}

test "Reader streams records through one buffer" {
    const source = "a,b\r\n\"c\"\"d\",e\r\n\nf";
    var fields: [2]Field = undefined;
    var scratch: [8]u8 = undefined;
    var reader: Reader = .init(source, &fields, &scratch, .{});

    const first = (try reader.next()).?;
    try testing.expectEqual(@as(usize, 2), first.len);
    try testing.expectEqualStrings("a", first[0].bytes);
    try testing.expectEqualStrings("b", first[1].bytes);
    try testing.expectEqual(@intFromPtr(&fields[0]), @intFromPtr(first.ptr));

    const second = (try reader.next()).?;
    try testing.expectEqual(@as(usize, 2), second.len);
    try testing.expectEqualStrings("c\"d", second[0].bytes);
    try testing.expectEqualStrings("e", second[1].bytes);
    try testing.expect(within(&scratch, second[0].bytes));
    try testing.expectEqual(@intFromPtr(&scratch[0]), @intFromPtr(second[0].bytes.ptr));

    // A blank line is a record with one empty bare field.
    const third = (try reader.next()).?;
    try testing.expectEqual(@as(usize, 1), third.len);
    try testing.expectEqualStrings("", third[0].bytes);
    try testing.expectEqual(Quote.bare, third[0].quote);

    const fourth = (try reader.next()).?;
    try testing.expectEqual(@as(usize, 1), fourth.len);
    try testing.expectEqualStrings("f", fourth[0].bytes);

    // The end of the source returns null, and stays there.
    try testing.expect((try reader.next()) == null);
    try testing.expect((try reader.next()) == null);
}

test "Reader rewinds scratch for each record" {
    const source = "\"a\"\"b\"\n\"c\"\"d\"";
    var fields: [2]Field = undefined;
    var scratch: [3]u8 = undefined;
    var reader: Reader = .init(source, &fields, &scratch, .{});

    const first = (try reader.next()).?;
    try testing.expectEqualStrings("a\"b", first[0].bytes);
    try testing.expectEqual(@intFromPtr(&scratch[0]), @intFromPtr(first[0].bytes.ptr));

    const second = (try reader.next()).?;
    try testing.expectEqualStrings("c\"d", second[0].bytes);
    try testing.expectEqual(@intFromPtr(&scratch[0]), @intFromPtr(second[0].bytes.ptr));

    // The first record's slice is only valid until the next call; the two
    // records share the same scratch bytes.
    try testing.expectEqualStrings("c\"d", first[0].bytes);
    try testing.expect((try reader.next()) == null);
}

test "parse output equals Reader output" {
    const sources = [_][]const u8{
        "",
        "a",
        "a,b\r\nc,d\r\n",
        "\"a,b\",\"c\"\"d\"\r\n\nlast",
        " a ,\tb\t\n,\"\"\n",
        "\"x\r\ny\",z\r\n",
        "h\xc3\xa9llo,\xff",
        "\"a\"\"b\",c",
    };
    for (sources) |source| {
        var parse_fields: [32]Field = undefined;
        var parse_records: [16]Record = undefined;
        var parse_scratch: [256]u8 = undefined;
        var diagnostics: Diagnostics = undefined;
        const doc = try parse(source, &parse_fields, &parse_records, &parse_scratch, .{
            .diagnostics = &diagnostics,
        });

        var reader_fields: [8]Field = undefined;
        var reader_scratch: [64]u8 = undefined;
        var reader: Reader = .init(source, &reader_fields, &reader_scratch, .{});
        var index: usize = 0;
        while (try reader.next()) |row| {
            try testing.expect(index < doc.records.len);
            const record = doc.records[index];
            try testing.expectEqual(record.fields.len, row.len);
            for (record.fields, row) |left, right| {
                try testing.expectEqualStrings(left.bytes, right.bytes);
                try testing.expectEqual(left.quote, right.quote);
            }
            index += 1;
        }
        try testing.expectEqual(doc.records.len, index);
    }

    // The two paths also report the same error and the same position.
    const bad_sources = [_][]const u8{
        "a\"b",
        "\"open",
        "\"a\"x",
        "a\rb",
        "x,\"one\r\ntwo",
    };
    for (bad_sources) |source| {
        var parse_fields: [8]Field = undefined;
        var parse_records: [4]Record = undefined;
        var parse_scratch: [64]u8 = undefined;
        var parse_diagnostics: Diagnostics = undefined;
        var reader_fields: [8]Field = undefined;
        var reader_scratch: [64]u8 = undefined;
        var reader_diagnostics: Diagnostics = undefined;

        const parse_error = parseError(
            source,
            &parse_fields,
            &parse_records,
            &parse_scratch,
            &parse_diagnostics,
        );
        const reader_error = readerError(
            source,
            &reader_fields,
            &reader_scratch,
            &reader_diagnostics,
        );
        try testing.expect(parse_error != null);
        try testing.expectEqual(parse_error.?, reader_error.?);
        try testing.expectEqual(parse_diagnostics, reader_diagnostics);
    }
}

fn parseError(
    source: []const u8,
    fields: []Field,
    records: []Record,
    scratch: []u8,
    diagnostics: *Diagnostics,
) ?Error {
    const result = parse(source, fields, records, scratch, .{
        .diagnostics = diagnostics,
    });
    if (result) |_| {
        return null;
    } else |problem| {
        return problem;
    }
}

fn readerError(
    source: []const u8,
    fields: []Field,
    scratch: []u8,
    diagnostics: *Diagnostics,
) ?Error {
    var reader: Reader = .init(source, fields, scratch, .{
        .diagnostics = diagnostics,
    });
    const result = reader.next();
    if (result) |_| {
        return null;
    } else |problem| {
        return problem;
    }
}

test "diagnostics" {
    var fields: [8]Field = undefined;
    var records: [4]Record = undefined;
    var scratch: [64]u8 = undefined;
    const Case = struct {
        source: []const u8,
        problem: Error,
        line: u32,
        column: u32,
        offset: usize,
    };
    const cases = [_]Case{
        // A quote inside a bare field points at the quote.
        .{
            .source = "a\"b",
            .problem = error.UnexpectedQuote,
            .line = 1,
            .column = 2,
            .offset = 1,
        },
        .{
            .source = "a,b\"c",
            .problem = error.UnexpectedQuote,
            .line = 1,
            .column = 4,
            .offset = 3,
        },
        // A CRLF inside a quoted field advances the line once, like an LF.
        .{
            .source = "\"a\r\nb\",c\"d",
            .problem = error.UnexpectedQuote,
            .line = 2,
            .column = 5,
            .offset = 8,
        },
        .{
            .source = "\"a\nb\",c\"d",
            .problem = error.UnexpectedQuote,
            .line = 2,
            .column = 5,
            .offset = 7,
        },
        // An unterminated field reports its opening quote, even when the end
        // of the source is on a later line.
        .{
            .source = "\"a",
            .problem = error.UnterminatedQuote,
            .line = 1,
            .column = 1,
            .offset = 0,
        },
        .{
            .source = "x,\"a",
            .problem = error.UnterminatedQuote,
            .line = 1,
            .column = 3,
            .offset = 2,
        },
        .{
            .source = "\"a\nb",
            .problem = error.UnterminatedQuote,
            .line = 1,
            .column = 1,
            .offset = 0,
        },
        .{
            .source = "\"a\"\"",
            .problem = error.UnterminatedQuote,
            .line = 1,
            .column = 1,
            .offset = 0,
        },
        .{
            .source = "a,\"one\r\ntwo",
            .problem = error.UnterminatedQuote,
            .line = 1,
            .column = 3,
            .offset = 2,
        },
        // A closing quote followed by anything but a delimiter, a line
        // ending, or the end of the source.
        .{
            .source = "\"a\"x",
            .problem = error.TrailingCharacters,
            .line = 1,
            .column = 4,
            .offset = 3,
        },
        .{
            .source = "\"a\" ",
            .problem = error.TrailingCharacters,
            .line = 1,
            .column = 4,
            .offset = 3,
        },
        .{
            .source = "\"a\" \"b\"",
            .problem = error.TrailingCharacters,
            .line = 1,
            .column = 4,
            .offset = 3,
        },
        .{
            .source = "\"a\"\n\"b\"x",
            .problem = error.TrailingCharacters,
            .line = 2,
            .column = 4,
            .offset = 7,
        },
        .{
            .source = "\"a\"\r\n\"b\"x",
            .problem = error.TrailingCharacters,
            .line = 2,
            .column = 4,
            .offset = 8,
        },
        // A lone CR outside quotes points at the CR.
        .{
            .source = "a\rb",
            .problem = error.InvalidLineEnding,
            .line = 1,
            .column = 2,
            .offset = 1,
        },
        .{
            .source = "a\r",
            .problem = error.InvalidLineEnding,
            .line = 1,
            .column = 2,
            .offset = 1,
        },
        .{
            .source = "a\nb\r",
            .problem = error.InvalidLineEnding,
            .line = 2,
            .column = 2,
            .offset = 3,
        },
        .{
            .source = "\"a\r\nb\"\rc",
            .problem = error.InvalidLineEnding,
            .line = 2,
            .column = 3,
            .offset = 6,
        },
        .{
            .source = "\rx",
            .problem = error.InvalidLineEnding,
            .line = 1,
            .column = 1,
            .offset = 0,
        },
    };
    for (cases) |case| {
        const d = try expectFailure(
            case.source,
            &fields,
            &records,
            &scratch,
            .{},
            case.problem,
        );
        try testing.expectEqual(case.problem, d.problem);
        try testing.expectEqual(case.line, d.line);
        try testing.expectEqual(case.column, d.column);
        try testing.expectEqual(case.offset, d.offset);
        // The diagnostics name a byte and a line that exist.
        try testing.expect(d.offset <= case.source.len);
        _ = lineText(case.source, d.line);
    }
}

test "diagnostic messages" {
    // Every problem has a message, and no two share one, so a log line names
    // the failure rather than a category.
    const problems = [_]Error{
        error.UnexpectedQuote,
        error.UnterminatedQuote,
        error.TrailingCharacters,
        error.InvalidLineEnding,
        error.InvalidDelimiter,
        error.FieldsFull,
        error.RecordsFull,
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

test "invalid delimiter" {
    const bad = [_]u8{ '"', '\r', '\n' };
    var fields: [4]Field = undefined;
    var records: [4]Record = undefined;
    var scratch: [32]u8 = undefined;
    for (bad) |delimiter| {
        // parse rejects the delimiter before reading a byte, on an empty or
        // non-empty source.
        for ([_][]const u8{ "", "a;b" }) |source| {
            var diagnostics: Diagnostics = undefined;
            try testing.expectError(error.InvalidDelimiter, parse(
                source,
                &fields,
                &records,
                &scratch,
                .{ .delimiter = delimiter, .diagnostics = &diagnostics },
            ));
            try testing.expectEqual(error.InvalidDelimiter, diagnostics.problem);
            try testing.expectEqual(@as(usize, 0), diagnostics.offset);
            try testing.expectEqual(@as(u32, 1), diagnostics.line);
            try testing.expectEqual(@as(u32, 1), diagnostics.column);
        }

        // Reader.next rejects it even when the source is empty.
        var reader_diagnostics: Diagnostics = undefined;
        var reader: Reader = .init("", &fields, &scratch, .{
            .delimiter = delimiter,
            .diagnostics = &reader_diagnostics,
        });
        try testing.expectError(error.InvalidDelimiter, reader.next());
        try testing.expectEqual(error.InvalidDelimiter, reader_diagnostics.problem);
        try testing.expectEqual(@as(usize, 0), reader_diagnostics.offset);

        // The writer validates the delimiter before writing a byte.
        var buffer: [32]u8 = undefined;
        var w: Io.Writer = .fixed(&buffer);
        var write_diagnostics: Diagnostics = undefined;
        try testing.expectError(error.InvalidDelimiter, writeField(&w, "a", .{
            .delimiter = delimiter,
            .diagnostics = &write_diagnostics,
        }));
        try testing.expectEqual(error.InvalidDelimiter, write_diagnostics.problem);
        try testing.expectEqual(@as(usize, 0), write_diagnostics.offset);
        try testing.expectEqualStrings("", w.buffered());

        try testing.expectError(error.InvalidDelimiter, writeRecord(&w, &.{"a"}, .{
            .delimiter = delimiter,
        }));
        try testing.expectEqualStrings("", w.buffered());

        // Zero fields still validates the delimiter.
        const no_fields: [0][]const u8 = .{};
        try testing.expectError(error.InvalidDelimiter, writeRecord(&w, &no_fields, .{
            .delimiter = delimiter,
        }));
        try testing.expectEqualStrings("", w.buffered());
    }
}

test "caller capacity" {
    var scratch: [64]u8 = undefined;
    var plenty: [8]Field = undefined;
    var some: [4]Record = undefined;

    // The field that does not fit is reported at its first byte.
    var one_field: [1]Field = undefined;
    const full = try expectFailure(
        "a,b",
        &one_field,
        &some,
        &scratch,
        .{},
        error.FieldsFull,
    );
    try testing.expectEqual(@as(usize, 2), full.offset);
    try testing.expectEqual(@as(u32, 1), full.line);
    try testing.expectEqual(@as(u32, 3), full.column);

    // A trailing delimiter starts another empty field.
    var two_fields: [2]Field = undefined;
    const trailing = try expectFailure(
        "a,b,",
        &two_fields,
        &some,
        &scratch,
        .{},
        error.FieldsFull,
    );
    try testing.expectEqual(@as(usize, 4), trailing.offset);
    try testing.expectEqual(@as(u32, 5), trailing.column);

    // The flat field array spans records.
    var two_slots: [2]Field = undefined;
    var two_records: [2]Record = undefined;
    const spilled = try expectFailure(
        "a\nb,c",
        &two_slots,
        &two_records,
        &scratch,
        .{},
        error.FieldsFull,
    );
    try testing.expectEqual(@as(usize, 4), spilled.offset);
    try testing.expectEqual(@as(u32, 2), spilled.line);
    try testing.expectEqual(@as(u32, 3), spilled.column);

    // RecordsFull reports the start of the record that did not fit.
    var one_record: [1]Record = undefined;
    const records_full = try expectFailure(
        "a\nb,c",
        &plenty,
        &one_record,
        &scratch,
        .{},
        error.RecordsFull,
    );
    try testing.expectEqual(@as(usize, 2), records_full.offset);
    try testing.expectEqual(@as(u32, 2), records_full.line);
    try testing.expectEqual(@as(u32, 1), records_full.column);

    // A blank second line is a record too.
    const blank_full = try expectFailure(
        "a\n\n",
        &plenty,
        &one_record,
        &scratch,
        .{},
        error.RecordsFull,
    );
    try testing.expectEqual(@as(usize, 2), blank_full.offset);

    // An empty source fits an empty record array.
    var no_records: [0]Record = undefined;
    var no_fields: [0]Field = undefined;
    const empty = try parse("", &no_fields, &no_records, &scratch, .{});
    try testing.expectEqual(@as(usize, 0), empty.records.len);

    // ScratchFull reports the opening quote of the field that needs it.
    var none: [0]u8 = undefined;
    const needs_scratch = try expectFailure(
        "\"a\"\"b\"",
        &plenty,
        &some,
        &none,
        .{},
        error.ScratchFull,
    );
    try testing.expectEqual(@as(usize, 0), needs_scratch.offset);
    try testing.expectEqual(@as(u32, 1), needs_scratch.line);
    try testing.expectEqual(@as(u32, 1), needs_scratch.column);

    // A source with no doubled quote needs no scratch at all.
    const borrowed = try parse("\"plain\",bare", &plenty, &some, &none, .{});
    try testing.expectEqualStrings("plain", borrowed.records[0].fields[0].bytes);
    try testing.expectEqualStrings("bare", borrowed.records[0].fields[1].bytes);

    // Scratch is monotonic in parse: the second record's decoded field does
    // not fit after the first fills the buffer.
    const two_rows = "\"a\"\"b\"\n\"c\"\"d\"";
    var three: [3]u8 = undefined;
    const second = try expectFailure(
        two_rows,
        &plenty,
        &some,
        &three,
        .{},
        error.ScratchFull,
    );
    try testing.expectEqual(@as(usize, 7), second.offset);
    try testing.expectEqual(@as(u32, 2), second.line);
    try testing.expectEqual(@as(u32, 1), second.column);

    // Reader rewinds scratch per record, so the same three bytes serve both
    // rows.
    var row_fields: [2]Field = undefined;
    var reader: Reader = .init(two_rows, &row_fields, &three, .{});
    const first_row = (try reader.next()).?;
    try testing.expectEqualStrings("a\"b", first_row[0].bytes);
    const second_row = (try reader.next()).?;
    try testing.expectEqualStrings("c\"d", second_row[0].bytes);
    try testing.expect((try reader.next()) == null);

    // Reader reports FieldsFull at the failing field start.
    var reader_fields: [1]Field = undefined;
    var reader_diagnostics: Diagnostics = undefined;
    var small: Reader = .init("a,b", &reader_fields, &scratch, .{
        .diagnostics = &reader_diagnostics,
    });
    try testing.expectError(error.FieldsFull, small.next());
    try testing.expectEqual(error.FieldsFull, reader_diagnostics.problem);
    try testing.expectEqual(@as(usize, 2), reader_diagnostics.offset);
    try testing.expectEqual(@as(u32, 1), reader_diagnostics.line);
    try testing.expectEqual(@as(u32, 3), reader_diagnostics.column);

    // And ScratchFull at the opening quote.
    var steal: [0]u8 = undefined;
    var reader_two: [4]Field = undefined;
    var tight: Reader = .init("\"a\"\"b\"", &reader_two, &steal, .{
        .diagnostics = &reader_diagnostics,
    });
    try testing.expectError(error.ScratchFull, tight.next());
    try testing.expectEqual(error.ScratchFull, reader_diagnostics.problem);
    try testing.expectEqual(@as(usize, 0), reader_diagnostics.offset);
}

test lineText {
    const source = "a,b\r\nc,d\ne\n\nf \"x\r\ny\",z";
    try testing.expectEqualStrings("a,b", lineText(source, 1));
    try testing.expectEqualStrings("c,d", lineText(source, 2));
    try testing.expectEqualStrings("e", lineText(source, 3));
    try testing.expectEqualStrings("", lineText(source, 4));
    try testing.expectEqualStrings("f \"x", lineText(source, 5));
    try testing.expectEqualStrings("y\",z", lineText(source, 6));
    try testing.expectEqualStrings("", lineText(source, 7));
    try testing.expectEqualStrings("", lineText(source, 0));

    // The diagnostics and the text agree on the line.
    var fields: [16]Field = undefined;
    var records: [8]Record = undefined;
    var scratch: [64]u8 = undefined;
    const d = try expectFailure(
        source,
        &fields,
        &records,
        &scratch,
        .{},
        error.UnexpectedQuote,
    );
    try testing.expectEqual(@as(u32, 5), d.line);
    try testing.expectEqual(@as(u32, 3), d.column);
    try testing.expectEqualStrings("f \"x", lineText(source, d.line));
}

test "a successful parse leaves the caller's diagnostics untouched" {
    const untouched: Diagnostics = .{
        .offset = std.math.maxInt(usize),
        .line = 0,
        .column = 0,
        .problem = error.ScratchFull,
    };
    var fields: [4]Field = undefined;
    var records: [4]Record = undefined;
    var scratch: [16]u8 = undefined;
    var diagnostics: Diagnostics = untouched;

    const doc = try parse("a,b\r\n", &fields, &records, &scratch, .{
        .diagnostics = &diagnostics,
    });
    try testing.expectEqualStrings("a", doc.records[0].fields[0].bytes);
    try testing.expectEqual(untouched, diagnostics);

    // A caller that wants no position passes no diagnostics, and still gets
    // the error.
    try testing.expectError(error.UnexpectedQuote, parse("a\"b", &fields, &records, &scratch, .{}));
}

fn expectField(input: []const u8, expected: []const u8, options: Options) !void {
    var buffer: [256]u8 = undefined;
    var w: Io.Writer = .fixed(&buffer);
    try writeField(&w, input, options);
    try testing.expectEqualStrings(expected, w.buffered());
}

test writeField {
    // A field that needs no quote is written unchanged, spaces and tabs
    // included.
    try expectField("a", "a", .{});
    try expectField(" a\tb ", " a\tb ", .{});
    try expectField("caf\xc3\xa9", "caf\xc3\xa9", .{});
    try expectField("\xff\x00", "\xff\x00", .{});

    // An empty field, and a field with the delimiter, a quote, CR, or LF, is
    // quoted.
    try expectField("", "\"\"", .{});
    try expectField("a,b", "\"a,b\"", .{});
    try expectField("a\"b", "\"a\"\"b\"", .{});
    try expectField("\"", "\"\"\"\"", .{});
    try expectField("a\r\nb", "\"a\r\nb\"", .{});
    try expectField("a\nb", "\"a\nb\"", .{});
    try expectField("a\rb", "\"a\rb\"", .{});

    // The delimiter decides what needs quoting.
    try expectField("a;b", "a;b", .{});
    try expectField("a;b", "\"a;b\"", .{ .delimiter = ';' });
    try expectField("a,b", "a,b", .{ .delimiter = ';' });
    try expectField("a\tb", "\"a\tb\"", .{ .delimiter = '\t' });
    try expectField("a b", "a b", .{ .delimiter = '\t' });

    // A full writer reports its own error.
    var buffer: [2]u8 = undefined;
    var w: Io.Writer = .fixed(&buffer);
    try testing.expectError(error.WriteFailed, writeField(&w, "a,b", .{}));
}

test writeRecord {
    const row = [_][]const u8{
        "a",
        "b,c",
        "d\"e",
        "",
        "f\ng",
        "h\r\ni",
        " j ",
        "caf\xc3\xa9",
    };

    // The bytes hand-composed for the default CRLF ending.
    var buffer: [256]u8 = undefined;
    var w: Io.Writer = .fixed(&buffer);
    try writeRecord(&w, &row, .{});
    try testing.expectEqualStrings(
        "a,\"b,c\",\"d\"\"e\",\"\",\"f\ng\",\"h\r\ni\", j ,caf\xc3\xa9\r\n",
        w.buffered(),
    );

    // The same row with the LF ending.
    var lf_buffer: [256]u8 = undefined;
    var lf_w: Io.Writer = .fixed(&lf_buffer);
    try writeRecord(&lf_w, &row, .{ .line_ending = .lf });
    try testing.expectEqualStrings(
        "a,\"b,c\",\"d\"\"e\",\"\",\"f\ng\",\"h\r\ni\", j ,caf\xc3\xa9\n",
        lf_w.buffered(),
    );

    // A semicolon delimiter with the LF ending.
    const semicolon_row = [_][]const u8{ "a,b", "c;d", "" };
    var semi_buffer: [64]u8 = undefined;
    var semi_w: Io.Writer = .fixed(&semi_buffer);
    try writeRecord(&semi_w, &semicolon_row, .{
        .delimiter = ';',
        .line_ending = .lf,
    });
    try testing.expectEqualStrings("a,b;\"c;d\";\"\"\n", semi_w.buffered());

    // A tab delimiter leaves a comma bare.
    const tab_row = [_][]const u8{ "a", "b\tc", "d,e" };
    var tab_buffer: [64]u8 = undefined;
    var tab_w: Io.Writer = .fixed(&tab_buffer);
    try writeRecord(&tab_w, &tab_row, .{ .delimiter = '\t' });
    try testing.expectEqualStrings("a\t\"b\tc\"\td,e\r\n", tab_w.buffered());

    // Zero fields writes only the line ending, in both forms.
    const no_fields: [0][]const u8 = .{};
    var zero_buffer: [8]u8 = undefined;
    var zero_w: Io.Writer = .fixed(&zero_buffer);
    try writeRecord(&zero_w, &no_fields, .{});
    try testing.expectEqualStrings("\r\n", zero_w.buffered());

    var zero_lf_buffer: [8]u8 = undefined;
    var zero_lf_w: Io.Writer = .fixed(&zero_lf_buffer);
    try writeRecord(&zero_lf_w, &no_fields, .{ .line_ending = .lf });
    try testing.expectEqualStrings("\n", zero_lf_w.buffered());

    // The zero-field output reads back as one empty bare field, because the
    // grammar has no zero-field record.
    var fields: [2]Field = undefined;
    var records: [2]Record = undefined;
    var scratch: [4]u8 = undefined;
    const blank = try parse("\r\n", &fields, &records, &scratch, .{});
    try testing.expectEqual(@as(usize, 1), blank.records.len);
    try testing.expectEqual(@as(usize, 1), blank.records[0].fields.len);
    try testing.expectEqualStrings("", blank.records[0].fields[0].bytes);
    try testing.expectEqual(Quote.bare, blank.records[0].fields[0].quote);

    // A full writer reports its own error.
    var small: [1]u8 = undefined;
    var small_w: Io.Writer = .fixed(&small);
    const pair = [_][]const u8{ "a", "b" };
    try testing.expectError(error.WriteFailed, writeRecord(&small_w, &pair, .{}));
}

test "writeRecord is writeField calls between the delimiters" {
    const rows = [_][]const []const u8{
        &.{ "a", "b,c", "d\"e" },
        &.{""},
        &.{ "x", "", " y " },
    };
    const configs = [_]Options{
        .{},
        .{ .line_ending = .lf },
        .{ .delimiter = ';' },
        .{ .delimiter = '\t', .line_ending = .lf },
    };
    for (configs) |options| {
        for (rows) |row| {
            var record_buffer: [128]u8 = undefined;
            var record_w: Io.Writer = .fixed(&record_buffer);
            try writeRecord(&record_w, row, options);

            var manual_buffer: [128]u8 = undefined;
            var manual_w: Io.Writer = .fixed(&manual_buffer);
            for (row, 0..) |field, i| {
                if (i != 0) try manual_w.writeByte(options.delimiter);
                try writeField(&manual_w, field, options);
            }
            try manual_w.writeAll(switch (options.line_ending) {
                .crlf => "\r\n",
                .lf => "\n",
            });
            try testing.expectEqualStrings(manual_w.buffered(), record_w.buffered());
        }
    }
}

test "writer round-trip" {
    const rows = [_][]const []const u8{
        &.{ "plain", " with spaces ", "\ttabbed\t" },
        &.{ "a,b", "c\"d", "e\r\nf" },
        &.{ "", "line\nbreak", "lone\rcr" },
        &.{ "caf\xc3\xa9", "\xff\x00", "h\xc3\xa9llo" },
        &.{ "semi;colon", "comma,here", "quote\"\"two" },
    };
    const configs = [_]Options{
        .{},
        .{ .line_ending = .lf },
        .{ .delimiter = ';', .line_ending = .crlf },
        .{ .delimiter = '\t', .line_ending = .lf },
    };
    for (configs) |options| {
        var output: [1024]u8 = undefined;
        var w: Io.Writer = .fixed(&output);
        for (rows) |row| try writeRecord(&w, row, options);
        const written = w.buffered();

        var fields: [32]Field = undefined;
        var records: [16]Record = undefined;
        var scratch: [1024]u8 = undefined;
        var diagnostics: Diagnostics = undefined;
        const doc = try parse(written, &fields, &records, &scratch, .{
            .delimiter = options.delimiter,
            .diagnostics = &diagnostics,
        });
        try testing.expectEqual(rows.len, doc.records.len);
        for (rows, doc.records) |want_row, record| {
            try testing.expectEqual(want_row.len, record.fields.len);
            for (want_row, record.fields) |want, field| {
                try testing.expectEqualStrings(want, field.bytes);
            }
        }
    }
}

/// The largest source the fuzz test hands to `parse`. Its scratch is the same
/// size, because decoded fields only shrink.
const fuzz_bytes = 192;

/// The largest written form of a fuzz source: quotable bytes double, every
/// field adds two quote bytes, and every record adds a terminator.
const fuzz_output = 2048;

test "fuzz: any bytes parse or diagnose, never panic" {
    try testing.fuzz({}, fuzzCsv, .{
        .corpus = &.{
            "",
            "a,b\r\nc,d\r\n",
            "\"a,b\",\"c\"\"d\"\n",
            "a,,\r\n\n\"x\r\ny\",z",
            "a;b;\"c;d\"\n",
            "a\tb\tc",
            "a,b\r",
            "a,\"open",
            "\"a\"x,b",
            "a\"b,c",
        },
    });
}

fn fuzzCsv(_: void, smith: *testing.Smith) anyerror!void {
    var bytes: [fuzz_bytes]u8 = undefined;
    smith.bytes(&bytes);
    try checkCsv(&bytes);

    // Map the same bytes onto the grammar's own alphabet, so quoting,
    // delimiters, and line endings are reached instead of stopping at an
    // ordinary byte.
    const alphabet = "a,\"\r\n; \t";
    for (&bytes) |*byte| byte.* = alphabet[byte.* % alphabet.len];
    try checkCsv(&bytes);
}

fn checkCsv(source: []const u8) !void {
    assert(source.len <= fuzz_bytes);
    try checkCsvOptions(source, .{});
    try checkCsvOptions(source, .{ .delimiter = ';', .line_ending = .lf });
    try checkCsvOptions(source, .{ .delimiter = '\t', .line_ending = .crlf });
}

fn checkCsvOptions(source: []const u8, options: Options) !void {
    // The full-size arrays always fit a source of this budget, so only a
    // syntax error can fail.
    var fields: [fuzz_bytes + 2]Field = undefined;
    var records: [fuzz_bytes + 2]Record = undefined;
    var scratch: [fuzz_bytes]u8 = undefined;
    var diagnostics: Diagnostics = undefined;
    var opts: Options = options;
    opts.diagnostics = &diagnostics;
    var doc: ?Doc = null;
    if (parse(source, &fields, &records, &scratch, opts)) |parsed| {
        doc = parsed;
        try checkDoc(source, &scratch, parsed);
    } else |problem| {
        try checkDiagnostics(source, &diagnostics, problem);
        switch (problem) {
            error.UnexpectedQuote,
            error.UnterminatedQuote,
            error.TrailingCharacters,
            error.InvalidLineEnding,
            => {},
            else => return error.UnexpectedCapacityError,
        }
    }

    // Small arrays and scratch reach the capacity errors.
    var small_fields: [2]Field = undefined;
    var small_records: [2]Record = undefined;
    var small_scratch: [4]u8 = undefined;
    var small_diagnostics: Diagnostics = undefined;
    var small_opts: Options = options;
    small_opts.diagnostics = &small_diagnostics;
    if (parse(source, &small_fields, &small_records, &small_scratch, small_opts)) |small| {
        try checkDoc(source, &small_scratch, small);
    } else |problem| {
        try checkDiagnostics(source, &small_diagnostics, problem);
    }

    // The reader streams the same rows the full parse holds, until its own
    // buffers run out or an error stops it.
    var reader_fields: [3]Field = undefined;
    var reader_scratch: [4]u8 = undefined;
    var reader_diagnostics: Diagnostics = undefined;
    var reader: Reader = .init(source, &reader_fields, &reader_scratch, .{
        .delimiter = options.delimiter,
        .diagnostics = &reader_diagnostics,
    });
    var row_index: usize = 0;
    var reader_failed = false;
    while (true) {
        const maybe_row = reader.next() catch |problem| {
            try checkDiagnostics(source, &reader_diagnostics, problem);
            reader_failed = true;
            break;
        };
        const row = maybe_row orelse break;
        try testing.expect(row.len >= 1);
        try testing.expect(row.len <= reader_fields.len);
        for (row) |field| try checkField(source, &reader_scratch, field);
        if (doc) |parsed| {
            try testing.expect(row_index < parsed.records.len);
            const want = parsed.records[row_index].fields;
            try testing.expectEqual(want.len, row.len);
            for (want, row) |left, right| {
                try testing.expectEqualStrings(left.bytes, right.bytes);
            }
        }
        row_index += 1;
    }
    if (doc) |parsed| {
        if (!reader_failed) try testing.expectEqual(parsed.records.len, row_index);
    } else {
        try testing.expect(reader_failed);
    }

    // Round-trip: write every record with the same delimiter and line ending,
    // then parse the output. The field bytes must match.
    if (doc) |parsed| {
        var output: [fuzz_output]u8 = undefined;
        var w: Io.Writer = .fixed(&output);
        var row: [fuzz_bytes + 2][]const u8 = undefined;
        for (parsed.records) |record| {
            for (record.fields, 0..) |field, i| row[i] = field.bytes;
            try writeRecord(&w, row[0..record.fields.len], options);
        }
        const written = w.buffered();
        var again_fields: [fuzz_bytes + 2]Field = undefined;
        var again_records: [fuzz_bytes + 2]Record = undefined;
        var again_scratch: [fuzz_output]u8 = undefined;
        const again = try parse(written, &again_fields, &again_records, &again_scratch, .{
            .delimiter = options.delimiter,
        });
        try testing.expectEqual(parsed.records.len, again.records.len);
        for (parsed.records, again.records) |left, right| {
            try testing.expectEqual(left.fields.len, right.fields.len);
            for (left.fields, right.fields) |a, b| {
                try testing.expectEqualStrings(a.bytes, b.bytes);
            }
        }
    }
}

fn checkDoc(source: []const u8, scratch: []const u8, doc: Doc) !void {
    for (doc.records) |record| {
        try testing.expect(record.fields.len >= 1);
        for (record.fields) |field| try checkField(source, scratch, field);
    }
}

fn checkField(source: []const u8, scratch: []const u8, field: Field) !void {
    try testing.expect(within(source, field.bytes) or within(scratch, field.bytes));
    if (field.quote == .bare) try testing.expect(within(source, field.bytes));
}

/// What any input must keep: no panic, a failure whose position agrees with
/// the error that came with it, and a message.
fn checkDiagnostics(source: []const u8, diagnostics: *const Diagnostics, problem: Error) !void {
    try testing.expectEqual(problem, diagnostics.problem);
    try testing.expect(diagnostics.offset <= source.len);
    const before = source[0..diagnostics.offset];
    const line = 1 + mem.count(u8, before, "\n");
    const line_start = if (mem.findScalarLast(u8, before, '\n')) |nl| nl + 1 else 0;
    try testing.expectEqual(@as(u32, @intCast(line)), diagnostics.line);
    try testing.expectEqual(
        @as(u32, @intCast(diagnostics.offset - line_start + 1)),
        diagnostics.column,
    );
    try testing.expect(diagnostics.message().len != 0);
    _ = lineText(source, diagnostics.line);
}

fn within(buf: []const u8, slice: []const u8) bool {
    if (slice.len == 0) return true;
    const start = @intFromPtr(buf.ptr);
    const at = @intFromPtr(slice.ptr);
    return at >= start and at + slice.len <= start + buf.len;
}

test {
    testing.refAllDecls(@This());
}
