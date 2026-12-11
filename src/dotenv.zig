//! `.env` file parsing: `KEY=VALUE` lines, quotes, comments, and the dialect
//! direnv accepts.
//!
//! std has no parser for this format, and every project that reads one writes
//! its own trimming, comment, and quoting rules. A loader that quietly
//! disagrees with the file it was given resolves an empty value or a stale
//! key, and the mistake shows up as a wrong port, not as an error. The parser
//! names the line that does not fit.
//!
//! `Dialect.strict` is the grammar this module started with:
//!
//! - One assignment per line. A line ends at `\n` or at the end of the
//!   source, and a `\r` immediately before either belongs to the terminator,
//!   so a CRLF file parses like an LF file. The source may start with a UTF-8
//!   BOM.
//! - Leading spaces and tabs are skipped. A line whose first other byte is
//!   `#` is a comment. A line of nothing but spaces and tabs is blank.
//! - `export` followed by a space or a tab before the key is ignored. The key
//!   matches `[A-Za-z_][A-Za-z0-9_]*`; anything else is
//!   `error.InvalidKey`. A line with no `=` is `error.MissingEquals`.
//! - Spaces and tabs around `=` and after an unquoted value are trimmed.
//! - An unquoted value runs to the end of the line. A `#` preceded by a space
//!   or a tab begins a comment; any other `#` is part of the value, so
//!   `PASSWORD=#secret` keeps its `#`.
//! - A single-quoted value is literal up to the next `'`. No escape is
//!   interpreted.
//! - A double-quoted value accepts `\n`, `\r`, `\t`, `\\`, `\"`, and `\$`.
//!   Any other escape is `error.InvalidEscape`. Both quoted forms may span
//!   lines, and inside them every byte is taken as written, CRLF included.
//! - A quoted value may be followed by spaces, a tab, and a comment on the
//!   same line. Anything else is `error.TrailingCharacters`.
//!
//! `Dialect.ruby` is the grammar of bkeepers/dotenv, the parser direnv ports,
//! and it behaves the way a direnv user expects:
//!
//! - The source splits at every run of `\r` and `\n`, so LF, CRLF, and CR
//!   files parse alike and a run of line breaks is one separator. A UTF-8 BOM
//!   is not part of the grammar and makes the first line invalid.
//! - Leading spaces, tabs, and form feeds are skipped. A line whose first
//!   other byte is `#` is a comment. A line of nothing but those bytes is
//!   blank.
//! - `export` followed by whitespace before the key is ignored, unless the
//!   line only parses with `export` as the key.
//! - The key is one or more bytes of `[A-Za-z0-9_.]`, so dotted keys and keys
//!   that start with a digit are accepted.
//! - The separator is `=` with optional whitespace around it, or `:` followed
//!   by at least one whitespace byte.
//! - A value is a single-quoted string, a double-quoted string, one or more
//!   unquoted bytes, or empty. An unquoted value ends at whitespace, a `#`,
//!   or the end of the line, so `A=b#c` is `b`; a quoted value keeps its `#`.
//! - A single-quoted value keeps its bytes literally. A double-quoted value
//!   turns `\n` and `\r` into a line feed and carriage
//!   return, then drops the backslash from every other `\x` except `\$`;
//!   `\$` is left for expansion.
//! - A quoted value is greedy. It ends at the last closing quote that leaves a
//!   valid trailer, so a quote in a trailing comment belongs to the value.
//!   Direnv's regexp says `\'`, but a Go regexp reads that as a plain `'`.
//! - A value that begins with a quote after the separator's spaces or tabs and
//!   does not close on the same line continues across lines until a line whose
//!   trimmed text ends in that quote. The lines are joined with `\n`. A
//!   multiline value that does not fit the grammar is skipped, as direnv skips
//!   it.
//! - Anything else is `error.InvalidLine`.
//!
//! Duplicate keys are kept in order, and `Doc.get` returns the last one;
//! nothing here decides which assignment the caller believes.
//!
//! The parse allocates nothing. A key or a value is a slice of the caller's
//! source, or of a caller-owned scratch buffer when a value needs decoding or
//! a multiline value needs joining. The entry list is a caller-owned array. A
//! file larger than either reports `error.EntriesFull` or
//! `error.ScratchFull` rather than growing.
//!
//! Expansion is a second layer. `expand` repoints values at a caller buffer and
//! takes the environment as a caller-supplied lookup, so the parser never reads
//! one itself. Its `Dialect.ruby` rule is `$VAR`, `${VAR}`, and
//! `${VAR:-fallback}`; the last is direnv's addition to Ruby's own `$VAR` and
//! `${VAR}`. Names already in the entries take precedence over the environment,
//! exactly as direnv resolves them. Only a `.ruby` document expands; a strict
//! document returns `error.WrongDialect` rather than guessing at its
//! already-decoded escapes. `parseExpanded` composes the two layers.

const std = @import("std");
const ascii = std.ascii;
const assert = std.debug.assert;
const mem = std.mem;
const print = std.debug.print;
const testing = std.testing;

/// The UTF-8 byte order mark, accepted at the start of a source and nowhere
/// else.
const bom = "\xEF\xBB\xBF";

/// The bytes that separate tokens: a space and a tab. A newline ends the line.
const blanks = " \t";

/// One `KEY=VALUE` assignment. `key` and `value` point into the caller's
/// source or scratch, and stay valid while both live. `line` is the 1-based
/// line where the key starts.
pub const Entry = struct {
    key: []const u8,
    value: []const u8,
    line: u32,
    /// How the value was written. Single-quoted values are not expanded.
    quote: Quote,
};

/// How a value was written in the source.
pub const Quote = enum {
    /// No quotes around the value.
    bare,
    /// Single quotes. The bytes are literal; `expand` leaves them alone.
    single,
    /// Double quotes. Escapes are decoded and `expand` applies.
    double,
};

/// Why a parse stopped.
pub const Error = error{
    /// A strict-dialect line is neither blank, a comment, nor an assignment.
    MissingEquals,
    /// A ruby-dialect line is not an assignment, a comment, or blank.
    InvalidLine,
    /// A strict-dialect key is empty or holds a byte outside
    /// `[A-Za-z_][A-Za-z0-9_]*`.
    InvalidKey,
    /// A backslash in a strict-dialect double-quoted value is followed by a
    /// byte outside `n`, `r`, `t`, `\`, `"`, and `$`.
    InvalidEscape,
    /// A quoted value reaches the end of the source with no closing quote.
    UnterminatedQuote,
    /// A strict-dialect quoted value is followed by a byte other than a blank,
    /// a comment, or the line terminator.
    TrailingCharacters,
    /// The caller's entry array is full.
    EntriesFull,
    /// The caller's scratch buffer is full.
    ScratchFull,
};

/// Where a parse stopped, and why. `parse` fills every field before it
/// returns the error, and writes nothing at all when the parse succeeds.
pub const Diagnostics = struct {
    /// Byte offset into the original source. For `EntriesFull` this is the
    /// start of the entry that did not fit; for `ScratchFull` it is the byte
    /// the parser was writing when the scratch ran out.
    offset: usize,
    /// The 1-based line of `offset`, counted on the original bytes.
    line: u32,
    /// The 1-based column of `offset`, counted in bytes from the last newline
    /// before it. On the first line a UTF-8 BOM counts like any other byte,
    /// the way `std.json.Diagnostics.getColumn` counts it.
    column: u32,
    /// The failure.
    problem: Error,

    /// The problem in a few words, for a log line.
    pub fn message(self: Diagnostics) []const u8 {
        return switch (self.problem) {
            error.MissingEquals => "a line with no '='",
            error.InvalidLine => "a line that is not an assignment",
            error.InvalidKey => "invalid key",
            error.InvalidEscape => "invalid escape",
            error.UnterminatedQuote => "unterminated quote",
            error.TrailingCharacters => "characters after a quoted value",
            error.EntriesFull => "no room for another entry",
            error.ScratchFull => "scratch buffer full",
        };
    }
};

/// Options for `parse`.
// ast-grep-ignore: public-struct-field-default -- options bag: call sites override one knob
pub const ParseOptions = struct {
    /// The grammar to parse.
    dialect: Dialect = .strict,
    /// Filled on a failed parse. Untouched when the parse succeeds.
    diagnostics: ?*Diagnostics = null,
};

/// The grammar a parse follows.
pub const Dialect = enum {
    /// The grammar documented first at the top of this module.
    strict,
    /// The grammar of bkeepers/dotenv, the parser direnv ports. `parse`
    /// returns the grammar's values; `expand` or `parseExpanded` adds direnv's
    /// variable expansion.
    ruby,
};

/// A parsed source: every entry in file order, duplicates included.
pub const Doc = struct {
    /// The entries in file order. A repeated key appears once per assignment.
    /// `parse` fills the caller's array; `expand` repoints each `value` at
    /// the expansion buffer.
    entries: []Entry,
    /// The dialect that produced the entries. `expand` accepts only `.ruby`,
    /// whose values carry the quote form expansion needs.
    dialect: Dialect,

    /// The value of the last entry for `key`, or null. The scan runs
    /// backwards, so the last assignment to a key wins. This is linear in the
    /// entry count, which for a configuration file is tens of entries.
    pub fn get(self: Doc, key: []const u8) ?[]const u8 {
        var i = self.entries.len;
        while (i > 0) {
            i -= 1;
            if (mem.eql(u8, self.entries[i].key, key)) return self.entries[i].value;
        }
        return null;
    }
};

/// Parse `source` into `entries`, with decoded and multiline values going
/// into `scratch`.
///
/// The strict dialect needs at most one byte of scratch per source byte: only
/// an escaped value is copied, and a decoded value is never longer than the
/// text it came from. The ruby dialect also copies a multiline value into
/// scratch before it decodes it, so a source that combines both can need up to
/// twice its length. Expansion is a second layer with its own buffer;
/// `parseExpanded` takes both.
///
/// Nothing is allocated. A key or value that needs no decoding or joining
/// points into `source`; a decoded or multiline key or value points into
/// `scratch`. The returned `Doc` is a window into `entries`. All three outlive
/// the `Doc`, and none of them may move while it is in use.
///
/// A capacity that is too small is an error, not a panic:
/// `error.EntriesFull` when the file holds more assignments than `entries`,
/// and `error.ScratchFull` when a value needs more bytes than `scratch` holds.
/// A caller that does not know the count allocates `entries` from an arena and
/// retries on `error.EntriesFull`.
///
/// A failure returns one of `Error`. Set `options.diagnostics` to a
/// `Diagnostics` value to receive the position of the byte that stopped the
/// parse. Nothing is copied: the parser writes into that value directly, and
/// it stays untouched when the parse succeeds.
pub fn parse(
    source: []const u8,
    entries: []Entry,
    scratch: []u8,
    options: ParseOptions,
) Error!Doc {
    return switch (options.dialect) {
        .strict => {
            var parser: Parser = .init(source, entries, scratch, options.diagnostics);
            return parser.run();
        },
        .ruby => {
            var parser: RubyParser = .init(source, entries, scratch, options.diagnostics);
            return parser.run();
        },
    };
}

/// The bytes of 1-based `line`, without the line terminator and without the
/// BOM that line 1 may start with. The result is empty when `line` is past
/// the last line. Use it to show the diagnostics for a failed parse beside
/// the text that caused them.
pub fn lineText(source: []const u8, line: u32) []const u8 {
    if (line == 0) return "";
    var start: usize = if (mem.startsWith(u8, source, bom)) bom.len else 0;
    var n: u32 = 1;
    while (n < line) : (n += 1) {
        const end = mem.findScalarPos(u8, source, start, '\n') orelse return "";
        start = end + 1;
    }
    const end = mem.findScalarPos(u8, source, start, '\n') orelse source.len;
    const stop = if (end > start and source[end - 1] == '\r') end - 1 else end;
    return source[start..stop];
}

/// A parsed value and its source form.
const Value = struct {
    bytes: []const u8,
    quote: Quote,
};

/// The single-pass scanner. `pos` is always the next byte to read, and `line`
/// follows it, so an entry's line number costs nothing extra.
const Parser = struct {
    source: []const u8,
    pos: usize,
    line: u32,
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
            .pos = if (mem.startsWith(u8, source, bom)) bom.len else 0,
            .line = 1,
            .entries = entries,
            .count = 0,
            .scratch = scratch,
            .written = 0,
            .diagnostics = diagnostics,
        };
    }

    fn run(self: *Parser) Error!Doc {
        while (self.pos < self.source.len) try self.statement();
        return .{ .entries = self.entries[0..self.count], .dialect = .strict };
    }

    /// One line: blank, a comment, or an assignment.
    fn statement(self: *Parser) Error!void {
        self.skipBlanks();
        if (self.atEol()) return self.endLine();
        if (self.source[self.pos] == '#') return self.endLine();
        try self.assignment();
    }

    fn assignment(self: *Parser) Error!void {
        const entry_line = self.line;
        if (self.exportPrefix()) self.skipBlanks();
        const key_start = self.pos;
        const equals = mem.findScalar(u8, self.source[key_start..self.lineEnd()], '=') orelse
            return self.fail(error.MissingEquals, key_start);
        const equals_pos = key_start + equals;
        const key = mem.trimEnd(u8, self.source[key_start..equals_pos], blanks);
        if (invalidKey(key)) |bad| return self.fail(error.InvalidKey, key_start + bad);

        self.pos = equals_pos + 1;
        self.skipBlanks();
        const value = try self.parseValue();
        try self.append(.{
            .key = key,
            .value = value.bytes,
            .line = entry_line,
            .quote = value.quote,
        }, key_start);
        self.endLine();
    }

    /// A value in any of the three forms. The first byte decides: a quote
    /// starts a quoted value, and everything else is unquoted.
    fn parseValue(self: *Parser) Error!Value {
        if (self.pos >= self.contentEnd()) return .{ .bytes = "", .quote = .bare };
        return switch (self.source[self.pos]) {
            '\'' => self.singleQuoted(),
            '"' => self.doubleQuoted(),
            else => self.bare(),
        };
    }

    /// A value with no quotes: the rest of the line, less a trailing comment.
    fn bare(self: *Parser) Value {
        const start = self.pos;
        const end = self.contentEnd();
        var stop = end;
        var i = start;
        while (i < end) : (i += 1) {
            if (self.source[i] != '#') continue;
            // A `#` begins a comment only after a blank. A value that starts
            // with one (`KEY=#secret`) keeps it, because the byte before is
            // the `=`.
            if (i > 0 and isBlank(self.source[i - 1])) {
                stop = i;
                break;
            }
        }
        self.pos = end;
        return .{
            .bytes = mem.trimEnd(u8, self.source[start..stop], blanks),
            .quote = .bare,
        };
    }

    fn singleQuoted(self: *Parser) Error!Value {
        const open = self.pos;
        const close = mem.findScalarPos(u8, self.source, open + 1, '\'') orelse
            return self.fail(error.UnterminatedQuote, open);
        self.line += @intCast(mem.count(u8, self.source[open..close], "\n"));
        self.pos = close + 1;
        try self.endQuoted();
        return .{ .bytes = self.source[open + 1 .. close], .quote = .single };
    }

    fn doubleQuoted(self: *Parser) Error!Value {
        const open = self.pos;
        // The value stays a slice of the source until the first escape, then
        // it moves to the scratch and stays there. An escape makes the value
        // one contiguous run either way, so no second copy is needed.
        var value_start: ?usize = null;
        var i = open + 1;
        while (i < self.source.len) {
            const byte = self.source[i];
            if (byte == '"') {
                const value = if (value_start) |start|
                    self.scratch[start..self.written]
                else
                    self.source[open + 1 .. i];
                self.line += @intCast(mem.count(u8, self.source[open + 1 .. i], "\n"));
                self.pos = i + 1;
                try self.endQuoted();
                return .{ .bytes = value, .quote = .double };
            }
            if (byte == '\\') {
                if (i + 1 == self.source.len) return self.fail(error.UnterminatedQuote, open);
                const decoded: u8 = switch (self.source[i + 1]) {
                    'n' => '\n',
                    'r' => '\r',
                    't' => '\t',
                    '\\' => '\\',
                    '"' => '"',
                    '$' => '$',
                    else => return self.fail(error.InvalidEscape, i),
                };
                if (value_start == null) {
                    value_start = self.written;
                    try self.pushSlice(self.source[open + 1 .. i], i);
                }
                try self.push(decoded, i);
                i += 2;
                continue;
            }
            if (value_start != null) try self.push(byte, i);
            i += 1;
        }
        return self.fail(error.UnterminatedQuote, open);
    }

    /// After a closing quote: blanks, then a comment or the line terminator.
    /// A comment needs a blank before its `#`, so a `#` glued to the quote is
    /// the mistake it looks like.
    fn endQuoted(self: *Parser) Error!void {
        const after = self.pos;
        const end = self.contentEnd();
        var i = after;
        while (i < end and isBlank(self.source[i])) i += 1;
        if (i >= end) return;
        if (self.source[i] == '#' and i > after) return;
        return self.fail(error.TrailingCharacters, i);
    }

    fn push(self: *Parser, byte: u8, origin: usize) Error!void {
        if (self.written == self.scratch.len) return self.fail(error.ScratchFull, origin);
        self.scratch[self.written] = byte;
        self.written += 1;
    }

    fn pushSlice(self: *Parser, bytes: []const u8, origin: usize) Error!void {
        if (bytes.len > self.scratch.len - self.written) {
            return self.fail(error.ScratchFull, origin);
        }
        @memcpy(self.scratch[self.written..][0..bytes.len], bytes);
        self.written += bytes.len;
    }

    fn append(self: *Parser, entry: Entry, origin: usize) Error!void {
        if (self.count == self.entries.len) return self.fail(error.EntriesFull, origin);
        self.entries[self.count] = entry;
        self.count += 1;
    }

    /// `export` followed by a blank is a prefix; anything else is the start
    /// of the key.
    fn exportPrefix(self: *Parser) bool {
        const rest = self.source[self.pos..];
        if (!mem.startsWith(u8, rest, "export")) return false;
        if (rest.len == "export".len or !isBlank(rest["export".len])) return false;
        self.pos += "export".len;
        return true;
    }

    fn skipBlanks(self: *Parser) void {
        while (self.pos < self.source.len and isBlank(self.source[self.pos])) self.pos += 1;
    }

    /// Nothing but the CRLF or the terminator is left on this line.
    fn atEol(self: Parser) bool {
        return self.pos >= self.contentEnd();
    }

    /// Consume the rest of the line and its terminator.
    fn endLine(self: *Parser) void {
        self.pos = self.lineEnd();
        if (self.pos < self.source.len) {
            self.pos += 1;
            self.line += 1;
        }
    }

    /// Index of the next `\n`, or the end of the source.
    fn lineEnd(self: Parser) usize {
        return mem.findScalarPos(u8, self.source, self.pos, '\n') orelse self.source.len;
    }

    /// `lineEnd` less the `\r` of a CRLF terminator. Both ends of a line stop
    /// here, so no caller sees a terminator byte.
    fn contentEnd(self: Parser) usize {
        const end = self.lineEnd();
        return if (end > self.pos and self.source[end - 1] == '\r') end - 1 else end;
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

/// The first byte of `key` that the grammar rejects, or null.
fn invalidKey(key: []const u8) ?usize {
    if (key.len == 0) return 0;
    if (!isKeyStart(key[0])) return 0;
    for (key[1..], 1..) |byte, i| {
        if (!isKeyByte(byte)) return i;
    }
    return null;
}

fn isKeyStart(byte: u8) bool {
    return byte == '_' or ascii.isAlphabetic(byte);
}

fn isKeyByte(byte: u8) bool {
    return isKeyStart(byte) or ascii.isDigit(byte);
}

/// Why `expand` stopped.
pub const ExpandError = error{
    /// The document came from `Dialect.strict`. Strict values do not carry the
    /// quote form expansion needs, and its `\$` is already decoded, so
    /// expanding one would silently change the value.
    WrongDialect,
    /// The caller's expansion buffer is full.
    ScratchFull,
};

/// The errors `parseExpanded` can return: a parse failure or an expansion
/// failure.
pub const ParseExpandedError = Error || ExpandError;

/// Expand `$VAR`, `${VAR}`, and `${VAR:-fallback}` in every entry, in file
/// order, repointing each value at `scratch`.
///
/// The document must come from `Dialect.ruby`; `Dialect.strict` returns
/// `error.WrongDialect` instead of expanding a value whose escape was already
/// decoded by the strict grammar.
///
/// `environment` is any value with a `pub fn get(self, name: []const u8)
/// ?[]const u8`. It returns the value for `name`, or null when the name is
/// unset. An empty slice is set-but-empty, which direnv treats like an unset
/// name when a `:-fallback` is present. Entries already parsed take precedence
/// over the environment; the scan runs backwards, so the last assignment
/// wins. A single-quoted value, and a value of one byte, is left alone.
/// `entry.value` points into `scratch` after expansion, or stays in the source
/// when the value has no `$`. `scratch` may not overlap the entries or the
/// source they point into.
///
/// On `error.ScratchFull` the entries before the failing one stay expanded.
///
/// This is the second layer: `parse` never reads an environment.
/// `parseExpanded` composes the two.
pub fn expand(doc: *Doc, scratch: []u8, environment: anytype) ExpandError!void {
    if (doc.dialect != .ruby) return error.WrongDialect;
    var writer: Expansion = .{ .scratch = scratch, .written = 0 };
    for (doc.entries, 0..) |*entry, i| {
        if (entry.quote == .single or entry.value.len <= 1) continue;
        if (mem.findScalar(u8, entry.value, '$') == null) continue;
        const start = writer.written;
        expandValue(entry.value, doc.entries[0..i], &writer, environment) catch |problem| {
            writer.written = start;
            return problem;
        };
        entry.value = scratch[start..writer.written];
    }
}

/// Parse and expand in one call: the value `Dialect.ruby` loads for `source`.
///
/// `scratch` holds the parse's decoded and multiline bytes; `expanded` holds the
/// expanded values. The two buffers are separate and may not overlap, because
/// an expanded value can be longer than anything in the source, so `scratch`'s
/// per-input contract does not cover it. A `.strict` document returns
/// `error.WrongDialect`; pass `.ruby` for direnv's values.
pub fn parseExpanded(
    source: []const u8,
    entries: []Entry,
    scratch: []u8,
    expanded: []u8,
    environment: anytype,
    options: ParseOptions,
) ParseExpandedError!Doc {
    var doc = try parse(source, entries, scratch, options);
    try expand(&doc, expanded, environment);
    return doc;
}

/// The expansion writer: a caller-owned buffer and the next free byte.
const Expansion = struct {
    scratch: []u8,
    written: usize,

    fn push(self: *Expansion, byte: u8) ExpandError!void {
        if (self.written == self.scratch.len) return error.ScratchFull;
        self.scratch[self.written] = byte;
        self.written += 1;
    }

    fn pushSlice(self: *Expansion, bytes: []const u8) ExpandError!void {
        if (bytes.len > self.scratch.len - self.written) return error.ScratchFull;
        @memcpy(self.scratch[self.written..][0..bytes.len], bytes);
        self.written += bytes.len;
    }
};

/// `\$` is a literal dollar sign; every other dollar is expanded by
/// `expandDollar`.
fn expandValue(
    value: []const u8,
    previous: []const Entry,
    writer: *Expansion,
    environment: anytype,
) ExpandError!void {
    var rest = value;
    while (mem.find(u8, rest, "\\$")) |at| {
        try expandDollar(rest[0..at], previous, writer, environment);
        try writer.push('$');
        rest = rest[at + 2 ..];
    }
    try expandDollar(rest, previous, writer, environment);
}

/// Go's `os.Expand`: `$name`, `${name}`, and the special one-byte names. The
/// name stops where Go's `isAlphaNum` stops; a malformed `${` is eaten the way
/// Go eats it.
fn expandDollar(
    s: []const u8,
    previous: []const Entry,
    writer: *Expansion,
    environment: anytype,
) ExpandError!void {
    var i: usize = 0;
    var j: usize = 0;
    while (j < s.len) : (j += 1) {
        if (s[j] != '$' or j + 1 == s.len) continue;
        try writer.pushSlice(s[i..j]);
        const shell = shellName(s[j + 1 ..]);
        if (shell.name.len == 0 and shell.consumed > 0) {
            // Malformed `${`; Go eats the dollar and the brace.
        } else if (shell.name.len == 0) {
            try writer.push('$');
        } else {
            try writeLookup(shell.name, previous, writer, environment);
        }
        j += shell.consumed;
        i = j + 1;
    }
    try writer.pushSlice(s[i..]);
}

const ShellName = struct {
    name: []const u8,
    consumed: usize,
};

fn shellName(s: []const u8) ShellName {
    assert(s.len != 0);
    if (s[0] == '{') {
        if (s.len > 2 and isShellSpecial(s[1]) and s[2] == '}') {
            return .{ .name = s[1..2], .consumed = 3 };
        }
        var i: usize = 1;
        while (i < s.len) : (i += 1) {
            if (s[i] != '}') continue;
            if (i == 1) return .{ .name = "", .consumed = 2 };
            return .{ .name = s[1..i], .consumed = i + 1 };
        }
        return .{ .name = "", .consumed = 1 };
    }
    if (isShellSpecial(s[0])) return .{ .name = s[0..1], .consumed = 1 };
    var i: usize = 0;
    while (i < s.len and isExpandNameByte(s[i])) i += 1;
    return .{ .name = s[0..i], .consumed = i };
}

fn isShellSpecial(byte: u8) bool {
    return switch (byte) {
        '*', '#', '$', '@', '!', '?', '-', '0'...'9' => true,
        else => false,
    };
}

fn isExpandNameByte(byte: u8) bool {
    return byte == '_' or ascii.isAlphanumeric(byte);
}

/// The direnv lookup order: the entries already parsed, then the environment,
/// then the `:-fallback`.
fn writeLookup(
    name: []const u8,
    previous: []const Entry,
    writer: *Expansion,
    environment: anytype,
) ExpandError!void {
    const cut = mem.find(u8, name, ":-");
    const key = if (cut) |at| name[0..at] else name;
    const fallback = if (cut) |at| name[at + 2 ..] else null;
    var i = previous.len;
    while (i > 0) {
        i -= 1;
        if (mem.eql(u8, previous[i].key, key)) return writer.pushSlice(previous[i].value);
    }
    if (environment.get(key)) |value| {
        if (value.len != 0) return writer.pushSlice(value);
    }
    if (fallback) |value| return writer.pushSlice(value);
}

/// The ruby-dialect scanner. It ports direnv's `pkg/dotenv`, including the
/// line regex's backtracking and the multiline collection, so a file direnv
/// accepts has the same values here.
const RubyParser = struct {
    source: []const u8,
    pos: usize,
    line: u32,
    entries: []Entry,
    count: usize,
    scratch: []u8,
    written: usize,
    diagnostics: ?*Diagnostics,

    fn init(
        source: []const u8,
        entries: []Entry,
        scratch: []u8,
        diagnostics: ?*Diagnostics,
    ) RubyParser {
        return .{
            .source = source,
            .pos = 0,
            .line = 1,
            .entries = entries,
            .count = 0,
            .scratch = scratch,
            .written = 0,
            .diagnostics = diagnostics,
        };
    }

    fn run(self: *RubyParser) Error!Doc {
        var multiline: ?Multiline = null;
        while (self.pos < self.source.len) {
            const current = self.nextLine().?;
            if (multiline) |*multi| {
                try multi.append(self, current);
                if (multi.closes(current.text)) {
                    try multi.finish(self);
                    multiline = null;
                }
                continue;
            }
            if (detectMultiline(current.text)) |opening| {
                var multi: Multiline = .{
                    .quote = opening.quote,
                    .line = current.number,
                    .start = current.start,
                    .scratch = self.written,
                    .opening_column = opening.column,
                };
                try multi.append(self, current);
                multiline = multi;
                continue;
            }
            const match = matchRubyLine(current.text) orelse
                return self.failAt(error.InvalidLine, current.start, current.number, 1);
            switch (match) {
                .ignored => {},
                .assignment => |assignment| try self.appendRuby(
                    assignment,
                    current.number,
                    current.start,
                    true,
                ),
            }
        }
        if (multiline) |multi| {
            return self.failAt(
                error.UnterminatedQuote,
                multi.start,
                multi.line,
                multi.opening_column,
            );
        }
        return .{ .entries = self.entries[0..self.count], .dialect = .ruby };
    }

    /// Split at each run of `\r` and `\n`, like direnv's `[\r\n]+`.
    fn nextLine(self: *RubyParser) ?Line {
        if (self.pos >= self.source.len) return null;
        const start = self.pos;
        const number = self.line;
        while (self.pos < self.source.len and
            self.source[self.pos] != '\n' and self.source[self.pos] != '\r')
        {
            self.pos += 1;
        }
        const text = self.source[start..self.pos];
        if (self.pos < self.source.len) {
            var breaks: u32 = 0;
            while (self.pos < self.source.len) {
                switch (self.source[self.pos]) {
                    '\r' => {
                        breaks += 1;
                        self.pos += 1;
                        if (self.pos < self.source.len and self.source[self.pos] == '\n') {
                            self.pos += 1;
                        }
                    },
                    '\n' => {
                        breaks += 1;
                        self.pos += 1;
                    },
                    else => break,
                }
            }
            self.line += breaks;
        }
        return .{ .text = text, .start = start, .number = number };
    }

    fn appendRuby(
        self: *RubyParser,
        assignment: Assignment,
        line: u32,
        base: usize,
        exact: bool,
    ) Error!void {
        const raw = assignment.value;
        var value = raw;
        var quote: Quote = .bare;
        if (raw.len > 1 and raw[0] == '\'' and raw[raw.len - 1] == '\'') {
            value = raw[1 .. raw.len - 1];
            quote = .single;
        } else if (raw.len > 1 and raw[0] == '"' and raw[raw.len - 1] == '"') {
            const origin = if (exact) base + assignment.value_offset else base;
            const column: u32 = if (exact) @intCast(assignment.value_offset + 1) else 1;
            value = try self.decodeDouble(raw[1 .. raw.len - 1], line, origin, column);
            quote = .double;
        }
        if (self.count == self.entries.len) {
            const origin = if (exact) base + assignment.key_offset else base;
            const column: u32 = if (exact) @intCast(assignment.key_offset + 1) else 1;
            return self.failAt(error.EntriesFull, origin, line, column);
        }
        self.entries[self.count] = .{
            .key = assignment.key,
            .value = value,
            .line = line,
            .quote = quote,
        };
        self.count += 1;
    }

    /// Direnv's double-quote decode: `\n` and `\r` first, then drop a backslash
    /// before any byte but `$`. Pass one writes into the caller's scratch; pass
    /// two compacts in place, because the output is never longer.
    fn decodeDouble(
        self: *RubyParser,
        inner: []const u8,
        line: u32,
        origin: usize,
        column: u32,
    ) Error![]const u8 {
        if (mem.findScalar(u8, inner, '\\') == null) return inner;
        const start = self.written;
        if (inner.len > self.scratch.len - start) {
            return self.failAt(error.ScratchFull, origin, line, column);
        }
        var out: usize = 0;
        var i: usize = 0;
        while (i < inner.len) {
            if (inner[i] == '\\' and i + 1 < inner.len) {
                switch (inner[i + 1]) {
                    'n' => {
                        self.scratch[start + out] = '\n';
                        out += 1;
                        i += 2;
                        continue;
                    },
                    'r' => {
                        self.scratch[start + out] = '\r';
                        out += 1;
                        i += 2;
                        continue;
                    },
                    else => {},
                }
            }
            self.scratch[start + out] = inner[i];
            out += 1;
            i += 1;
        }
        var read: usize = 0;
        var write: usize = 0;
        while (read < out) {
            const drop = self.scratch[start + read] == '\\' and
                read + 1 < out and self.scratch[start + read + 1] != '$';
            if (drop) read += 1;
            self.scratch[start + write] = self.scratch[start + read];
            write += 1;
            read += 1;
        }
        self.written = start + write;
        return self.scratch[start..self.written];
    }

    fn pushScratch(
        self: *RubyParser,
        byte: u8,
        origin: usize,
        line: u32,
        column: u32,
    ) Error!void {
        if (self.written == self.scratch.len) {
            return self.failAt(error.ScratchFull, origin, line, column);
        }
        self.scratch[self.written] = byte;
        self.written += 1;
    }

    fn pushScratchSlice(
        self: *RubyParser,
        bytes: []const u8,
        origin: usize,
        line: u32,
        column: u32,
    ) Error!void {
        if (bytes.len > self.scratch.len - self.written) {
            return self.failAt(error.ScratchFull, origin, line, column);
        }
        @memcpy(self.scratch[self.written..][0..bytes.len], bytes);
        self.written += bytes.len;
    }

    fn failAt(
        self: *RubyParser,
        problem: Error,
        offset: usize,
        line: u32,
        column: u32,
    ) Error {
        if (self.diagnostics) |diagnostics| {
            diagnostics.* = .{
                .offset = offset,
                .line = line,
                .column = column,
                .problem = problem,
            };
        }
        return problem;
    }
};

const Line = struct {
    text: []const u8,
    start: usize,
    number: u32,
};

const Opening = struct {
    quote: u8,
    column: u32,
};

const Multiline = struct {
    quote: u8,
    line: u32,
    start: usize,
    scratch: usize,
    opening_column: u32,

    fn append(self: *Multiline, parser: *RubyParser, current: Line) Error!void {
        if (parser.written != self.scratch) {
            try parser.pushScratch('\n', current.start, current.number, 1);
        }
        try parser.pushScratchSlice(current.text, current.start, current.number, 1);
    }

    fn closes(self: Multiline, text: []const u8) bool {
        const trimmed = trimRightSpace(text);
        return trimmed.len != 0 and trimmed[trimmed.len - 1] == self.quote;
    }

    fn finish(self: *Multiline, parser: *RubyParser) Error!void {
        const combined = parser.scratch[self.scratch..parser.written];
        const match = matchRubyLine(combined) orelse {
            parser.written = self.scratch;
            return;
        };
        switch (match) {
            .ignored => parser.written = self.scratch,
            .assignment => |assignment| try parser.appendRuby(
                assignment,
                self.line,
                self.start,
                false,
            ),
        }
    }
};

/// A line that fits the ruby grammar: its key, the raw value (quotes still on),
/// and where each starts in the line buffer.
const Assignment = struct {
    key: []const u8,
    value: []const u8,
    key_offset: usize,
    value_offset: usize,
};

const RubyMatch = union(enum) {
    ignored,
    assignment: Assignment,
};

/// The port of direnv's line regex, including the alternation order. A quoted
/// value is tried first; when its trailer does not fit, the unquoted run is
/// tried, because direnv's regex backtracks.
fn matchRubyLine(line: []const u8) ?RubyMatch {
    var pos: usize = 0;
    while (pos < line.len and isRegexSpace(line[pos])) pos += 1;
    if (pos == line.len) return .ignored;
    if (line[pos] == '#') return .ignored;
    if (mem.startsWith(u8, line[pos..], "export")) {
        const after_export = pos + "export".len;
        if (after_export < line.len and isRegexSpace(line[after_export])) {
            var after = after_export;
            while (after < line.len and isRegexSpace(line[after])) after += 1;
            if (matchAssignment(line, after)) |assignment| {
                return .{ .assignment = assignment };
            }
        }
    }
    if (matchAssignment(line, pos)) |assignment| return .{ .assignment = assignment };
    return null;
}

fn matchAssignment(line: []const u8, start: usize) ?Assignment {
    var pos = start;
    const key_start = pos;
    while (pos < line.len and isRubyKeyByte(line[pos])) pos += 1;
    if (pos == key_start) return null;
    const key = line[key_start..pos];

    var equals = pos;
    while (equals < line.len and isRegexSpace(line[equals])) equals += 1;
    if (equals < line.len and line[equals] == '=') {
        pos = equals + 1;
        while (pos < line.len and isRegexSpace(line[pos])) pos += 1;
    } else {
        if (pos >= line.len or line[pos] != ':') return null;
        pos += 1;
        if (pos >= line.len or !isRegexSpace(line[pos])) return null;
        while (pos < line.len and isRegexSpace(line[pos])) pos += 1;
    }

    const value_start = pos;
    var value: ?[]const u8 = null;

    if (pos < line.len and line[pos] == '\'') {
        value = quotedValue(line, pos, '\'');
    }
    if (value == null and pos < line.len and line[pos] == '"') {
        value = quotedValue(line, pos, '"');
    }
    if (value == null) {
        var end = pos;
        while (end < line.len and !isRegexSpace(line[end]) and line[end] != '#') end += 1;
        if (end > pos and validTrailer(line, end)) value = line[pos..end];
    }
    if (value == null and validTrailer(line, pos)) value = line[pos..pos];
    if (value == null) return null;
    return .{
        .key = key,
        .value = value.?,
        .key_offset = key_start,
        .value_offset = value_start,
    };
}

/// The longest quoted value whose closing quote leaves a valid trailer, or
/// null. Direnv's `'(?:\'|[^'])*'` is greedy, and `\'` in a Go regexp is just
/// `'`, so the value runs to the last quote that fits, not the first one.
fn quotedValue(line: []const u8, open: usize, quote: u8) ?[]const u8 {
    var i = line.len;
    while (i > open + 1) {
        i -= 1;
        if (line[i] == quote and validTrailer(line, i + 1)) return line[open .. i + 1];
    }
    return null;
}

/// After a value: whitespace, then either the end or a comment. Go's `.` does
/// not match a newline, so a comment with a newline after it does not fit.
fn validTrailer(line: []const u8, start: usize) bool {
    var i = start;
    while (i < line.len and isRegexSpace(line[i])) i += 1;
    if (i == line.len) return true;
    if (line[i] != '#') return false;
    return mem.findScalar(u8, line[i..], '\n') == null;
}

/// A start-of-value quote that has no close on this line begins a multiline
/// value, but only when the line first has an `=` or `:` after the key.
fn detectMultiline(line: []const u8) ?Opening {
    const trimmed = mem.trimStart(u8, line, " \t");
    if (mem.startsWith(u8, trimmed, "#")) return null;
    var sep: ?usize = null;
    for (line, 0..) |byte, i| {
        if (byte == '=' or byte == ':') {
            sep = i;
            break;
        }
    }
    const sep_index = sep orelse return null;
    if (sep_index == 0 or sep_index + 1 >= line.len) return null;
    var pos = sep_index + 1;
    while (pos < line.len and (line[pos] == ' ' or line[pos] == '\t')) pos += 1;
    if (pos >= line.len) return null;
    const quote = line[pos];
    if (quote != '\'' and quote != '"') return null;
    if (!unclosedQuote(line[pos..])) return null;
    return .{
        .quote = quote,
        .column = @intCast(pos + 1),
    };
}

/// The quote closes only at an unescaped quote. A backslash skips the quote it
/// escapes and nothing else.
fn unclosedQuote(value: []const u8) bool {
    const quote = value[0];
    var i: usize = 1;
    while (i < value.len) : (i += 1) {
        if (value[i] == '\\') {
            if (i + 1 < value.len and value[i + 1] == quote) i += 1;
        } else if (value[i] == quote) {
            return false;
        }
    }
    return true;
}

/// Go's regexp `\s`: tab, newline, form feed, carriage return, space. It is
/// not `std.ascii.isWhitespace`; vertical tab is outside the class.
fn isRegexSpace(byte: u8) bool {
    return switch (byte) {
        ' ', '\t', '\n', '\r', 0x0C => true,
        else => false,
    };
}

/// Go's `[\w.]`: ASCII letters, digits, underscore, and dot.
fn isRubyKeyByte(byte: u8) bool {
    return ascii.isAlphanumeric(byte) or byte == '_' or byte == '.';
}

/// `strings.TrimSpace`, used by direnv to decide whether the closing quote of a
/// multiline value is at the end of its line.
fn trimRightSpace(bytes: []const u8) []const u8 {
    var end = bytes.len;
    while (end > 0) {
        const rune = decodeLastRune(bytes[0..end]);
        if (!isUnicodeSpace(rune.codepoint)) break;
        end -= rune.len;
    }
    return bytes[0..end];
}

const Rune = struct {
    codepoint: u21,
    len: usize,
};

fn decodeLastRune(bytes: []const u8) Rune {
    var len: usize = 1;
    while (len <= 4 and len <= bytes.len) : (len += 1) {
        const start = bytes.len - len;
        const sequence = std.unicode.utf8ByteSequenceLength(bytes[start]) catch continue;
        if (sequence != len) continue;
        const codepoint: u21 = switch (len) {
            1 => bytes[start],
            2 => std.unicode.utf8Decode2(bytes[start..][0..2].*) catch
                return .{ .codepoint = 0xFFFD, .len = 1 },
            3 => std.unicode.utf8Decode3(bytes[start..][0..3].*) catch
                return .{ .codepoint = 0xFFFD, .len = 1 },
            4 => std.unicode.utf8Decode4(bytes[start..][0..4].*) catch
                return .{ .codepoint = 0xFFFD, .len = 1 },
            else => unreachable,
        };
        return .{ .codepoint = codepoint, .len = len };
    }
    return .{ .codepoint = 0xFFFD, .len = 1 };
}

/// Go's `unicode.IsSpace`.
fn isUnicodeSpace(codepoint: u21) bool {
    return switch (codepoint) {
        0x09...0x0D,
        0x20,
        0x85,
        0xA0,
        0x1680,
        0x2000...0x200A,
        0x2028,
        0x2029,
        0x202F,
        0x205F,
        0x3000,
        => true,
        else => false,
    };
}

test parse {
    const source =
        \\# a comment
        \\PORT=8080
        \\export HOST=127.0.0.1
        \\
        \\GREETING='hello world'
        \\
    ;
    var entries: [8]Entry = undefined;
    var scratch: [64]u8 = undefined;
    const doc = try expectDoc(source, &entries, &scratch);

    try testing.expectEqual(@as(usize, 3), doc.entries.len);
    try testing.expectEqualStrings("PORT", doc.entries[0].key);
    try testing.expectEqualStrings("8080", doc.entries[0].value);
    try testing.expectEqual(@as(u32, 2), doc.entries[0].line);
    try testing.expectEqualStrings("HOST", doc.entries[1].key);
    try testing.expectEqual(@as(u32, 3), doc.entries[1].line);
    try testing.expectEqualStrings("hello world", doc.get("GREETING").?);
    try testing.expect(doc.get("MISSING") == null);

    // A key is a slice of the caller's bytes, not a copy.
    const key_at = mem.find(u8, source, "PORT").?;
    try testing.expectEqual(@intFromPtr(source[key_at..].ptr), @intFromPtr(doc.entries[0].key.ptr));
}

test "strict records the quote form" {
    var entries: [4]Entry = undefined;
    var scratch: [32]u8 = undefined;
    const doc = try expectDoc("A=one\nB='two'\nC=\"three\"\n", &entries, &scratch);
    try testing.expectEqual(Quote.bare, doc.entries[0].quote);
    try testing.expectEqual(Quote.single, doc.entries[1].quote);
    try testing.expectEqual(Quote.double, doc.entries[2].quote);
}

test "duplicate keys keep their order and get returns the last" {
    var entries: [4]Entry = undefined;
    var scratch: [16]u8 = undefined;
    const doc = try expectDoc("A=1\nA=2\nA=3\n", &entries, &scratch);
    try testing.expectEqual(@as(usize, 3), doc.entries.len);
    try testing.expectEqualStrings("1", doc.entries[0].value);
    try testing.expectEqualStrings("2", doc.entries[1].value);
    try testing.expectEqualStrings("3", doc.entries[2].value);
    try testing.expectEqualStrings("3", doc.get("A").?);
}

test "unquoted values" {
    var entries: [16]Entry = undefined;
    var scratch: [64]u8 = undefined;

    // Whitespace around the `=` and after the value is trimmed.
    const doc = try expectDoc(
        "A = 1\nB\t=\t2  \nC=3\n",
        &entries,
        &scratch,
    );
    try testing.expectEqualStrings("1", doc.get("A").?);
    try testing.expectEqualStrings("2", doc.get("B").?);
    try testing.expectEqualStrings("3", doc.get("C").?);

    // The first `=` separates the key; the rest belong to the value.
    const equals = try expectDoc("URL=a=b=c\n", &entries, &scratch);
    try testing.expectEqualStrings("a=b=c", equals.get("URL").?);

    // A value that is only whitespace is empty.
    const blank = try expectDoc("EMPTY=   \n", &entries, &scratch);
    try testing.expectEqualStrings("", blank.get("EMPTY").?);

    // A `#` after a blank begins a comment; inside a word it is literal, and
    // so is one at the start of the value.
    const hashes = try expectDoc(
        "A=one # trailing\nB=two#three\nC=#four\nD= # comment\n",
        &entries,
        &scratch,
    );
    try testing.expectEqualStrings("one", hashes.get("A").?);
    try testing.expectEqualStrings("two#three", hashes.get("B").?);
    try testing.expectEqualStrings("#four", hashes.get("C").?);
    try testing.expectEqualStrings("", hashes.get("D").?);

    // Spaces and tabs inside the value stay.
    const inner = try expectDoc("A=one two\tthree\n", &entries, &scratch);
    try testing.expectEqualStrings("one two\tthree", inner.get("A").?);
}

test "quoted values" {
    var entries: [8]Entry = undefined;
    var scratch: [128]u8 = undefined;

    // Single quotes are literal, including a backslash and a `#`.
    const single = try expectDoc(
        \\A='raw \n stays # here'
        \\
    , &entries, &scratch);
    try testing.expectEqualStrings("raw \\n stays # here", single.get("A").?);

    // Every accepted escape in one value.
    const double = try expectDoc(
        \\A="one\ntwo\tthree\\four\"five\$six\r"
        \\
    , &entries, &scratch);
    try testing.expectEqualStrings("one\ntwo\tthree\\four\"five$six\r", double.get("A").?);

    // A double-quoted value with no escape stays a slice of the source.
    const source = "A=\"plain\"\n";
    const plain = try expectDoc(source, &entries, &scratch);
    const value = plain.get("A").?;
    try testing.expectEqualStrings("plain", value);
    try testing.expectEqual(@intFromPtr(source[3..].ptr), @intFromPtr(value.ptr));

    // Quoted values may span lines, and the next entry's line number follows.
    const multi = try expectDoc(
        "A=\"one\ntwo\"\nB=2\n",
        &entries,
        &scratch,
    );
    try testing.expectEqualStrings("one\ntwo", multi.get("A").?);
    try testing.expectEqual(@as(u32, 3), multi.entries[1].line);

    // A quoted value may be followed by blanks and a comment.
    const comment = try expectDoc("A=\"one\"  # here\nB=2\n", &entries, &scratch);
    try testing.expectEqualStrings("one", comment.get("A").?);
    try testing.expectEqual(@as(u32, 2), comment.entries[1].line);

    // A value starting with a quote is quoted; a quote inside a word is not.
    const apostrophe = try expectDoc("A=it's fine\n", &entries, &scratch);
    try testing.expectEqualStrings("it's fine", apostrophe.get("A").?);

    // An empty quoted value is empty, not a diagnostic.
    const empty = try expectDoc("A=''\nB=\"\"\n", &entries, &scratch);
    try testing.expectEqualStrings("", empty.get("A").?);
    try testing.expectEqualStrings("", empty.get("B").?);
}

test "empty and short sources" {
    var entries: [4]Entry = undefined;
    var scratch: [16]u8 = undefined;

    // An empty file has no entries.
    try testing.expectEqual(@as(usize, 0), (try expectDoc("", &entries, &scratch)).entries.len);

    // A key at the end of the file with an empty value, and no trailing
    // newline anywhere.
    const doc = try expectDoc("A=1\nB=", &entries, &scratch);
    try testing.expectEqual(@as(usize, 2), doc.entries.len);
    try testing.expectEqualStrings("", doc.get("B").?);

    // No trailing newline on the last assignment is the same as one.
    const no_newline = try expectDoc("A=last", &entries, &scratch);
    try testing.expectEqualStrings("last", no_newline.get("A").?);
}

test "export prefix" {
    var entries: [4]Entry = undefined;
    var scratch: [16]u8 = undefined;

    const doc = try expectDoc("export A=1\nexport\tB=2\n", &entries, &scratch);
    try testing.expectEqualStrings("1", doc.get("A").?);
    try testing.expectEqualStrings("2", doc.get("B").?);

    // Without a blank after it, `export` is part of the key.
    const glued = try expectDoc("exportA=1\nexport=2\n", &entries, &scratch);
    try testing.expectEqualStrings("1", glued.get("exportA").?);
    try testing.expectEqualStrings("2", glued.get("export").?);
}

test "BOM and CRLF" {
    var entries: [4]Entry = undefined;
    var scratch: [32]u8 = undefined;

    const doc = try expectDoc("\xEF\xBB\xBFA=1\r\nB=2\r\n", &entries, &scratch);
    try testing.expectEqual(@as(usize, 2), doc.entries.len);
    try testing.expectEqualStrings("A", doc.entries[0].key);
    try testing.expectEqualStrings("1", doc.entries[0].value);
    try testing.expectEqual(@as(u32, 1), doc.entries[0].line);
    try testing.expectEqual(@as(u32, 2), doc.entries[1].line);
    try testing.expectEqualStrings("2", doc.get("B").?);

    // The offsets, the lines, and the columns count the original bytes, BOM
    // and CRLF included.
    const bad = try expectFailure(
        "\xEF\xBB\xBFA=1\r\nB.c=2\r\n",
        &entries,
        &scratch,
        error.InvalidKey,
    );
    try testing.expectEqual(@as(u32, 2), bad.line);
    try testing.expectEqual(@as(u32, 2), bad.column);
    try testing.expectEqual(@as(usize, 9), bad.offset);

    // A trailing `\r` with no `\n` is part of the last terminator.
    const last = try expectDoc("A=1\r", &entries, &scratch);
    try testing.expectEqualStrings("1", last.get("A").?);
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
        // A key outside the grammar is an error, and the position points at
        // the first offending byte.
        .{
            .source = "A=1\nFOO.BAR=2\n",
            .problem = error.InvalidKey,
            .line = 2,
            .column = 4,
            .offset = 7,
        },
        .{
            .source = "1A=2",
            .problem = error.InvalidKey,
            .line = 1,
            .column = 1,
            .offset = 0,
        },
        .{
            .source = "A-B=2",
            .problem = error.InvalidKey,
            .line = 1,
            .column = 2,
            .offset = 1,
        },
        .{
            .source = "=2",
            .problem = error.InvalidKey,
            .line = 1,
            .column = 1,
            .offset = 0,
        },
        .{
            .source = "A=1\n\nNO ASSIGN=1\n",
            .problem = error.InvalidKey,
            .line = 3,
            .column = 3,
            .offset = 7,
        },
        .{
            .source = "\n\nFOO",
            .problem = error.MissingEquals,
            .line = 3,
            .column = 1,
            .offset = 2,
        },
        .{
            .source = "A=\"\\q\"",
            .problem = error.InvalidEscape,
            .line = 1,
            .column = 4,
            .offset = 3,
        },
        .{
            .source = "A='open",
            .problem = error.UnterminatedQuote,
            .line = 1,
            .column = 3,
            .offset = 2,
        },
        .{
            .source = "A=\"open",
            .problem = error.UnterminatedQuote,
            .line = 1,
            .column = 3,
            .offset = 2,
        },
        .{
            .source = "A=\"x\\",
            .problem = error.UnterminatedQuote,
            .line = 1,
            .column = 3,
            .offset = 2,
        },
        // A multiline value reports the line and the column the escape is on.
        .{
            .source = "A=\"one\n\\q\"",
            .problem = error.InvalidEscape,
            .line = 2,
            .column = 1,
            .offset = 7,
        },
        .{
            .source = "A='x' y",
            .problem = error.TrailingCharacters,
            .line = 1,
            .column = 7,
            .offset = 6,
        },
        .{
            .source = "A=\"x\"#c",
            .problem = error.TrailingCharacters,
            .line = 1,
            .column = 6,
            .offset = 5,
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
        error.MissingEquals,
        error.InvalidLine,
        error.InvalidKey,
        error.InvalidEscape,
        error.UnterminatedQuote,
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
    var small: [1]Entry = undefined;
    var scratch: [32]u8 = undefined;

    // More assignments than slots: the entry that did not fit names its line.
    const full = try expectFailure("A=1\nB=2\n", &small, &scratch, error.EntriesFull);
    try testing.expectEqual(@as(u32, 2), full.line);
    try testing.expectEqual(@as(u32, 1), full.column);
    try testing.expectEqual(@as(usize, 4), full.offset);

    // The scratch holds the whole decoded value, not just the escape bytes.
    var entries: [4]Entry = undefined;
    var three: [3]u8 = undefined;
    const decoded = try expectDoc("A=\"x\\ny\"", &entries, &three);
    try testing.expectEqualStrings("x\ny", decoded.get("A").?);

    var none: [0]u8 = undefined;
    _ = try expectFailure("A=\"\\n\\t\"", &entries, &none, error.ScratchFull);
    // A source with no escape needs no scratch at all.
    const plain = try expectDoc("A=\"plain\"", &entries, &none);
    try testing.expectEqualStrings("plain", plain.get("A").?);
}

test "several escapes in one value decode in place" {
    const source = "A=\"\\tone\\ntwo\\\\three\"\n";
    var entries: [2]Entry = undefined;
    var scratch: [source.len]u8 = undefined;
    const doc = try expectDoc(source, &entries, &scratch);
    try testing.expectEqualStrings("\tone\ntwo\\three", doc.get("A").?);
}

test "lineText" {
    const source = "\xEF\xBB\xBFA=1\r\nB=2\n\nC='x' y";
    try testing.expectEqualStrings("A=1", lineText(source, 1));
    try testing.expectEqualStrings("B=2", lineText(source, 2));
    try testing.expectEqualStrings("", lineText(source, 3));
    try testing.expectEqualStrings("C='x' y", lineText(source, 4));
    try testing.expectEqualStrings("", lineText(source, 5));
    try testing.expectEqualStrings("", lineText(source, 0));

    // The diagnostics and the text agree on the line.
    var entries: [8]Entry = undefined;
    var scratch: [32]u8 = undefined;
    const d = try expectFailure(source, &entries, &scratch, error.TrailingCharacters);
    try testing.expectEqualStrings("C='x' y", lineText(source, d.line));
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

    const doc = try parse("A=1\n", &entries, &scratch, .{ .diagnostics = &diagnostics });
    try testing.expectEqualStrings("1", doc.get("A").?);
    try testing.expectEqual(untouched, diagnostics);

    // A caller that wants no position passes no diagnostics, and still gets
    // the error.
    try testing.expectError(error.InvalidKey, parse("A.b=1\n", &entries, &scratch, .{}));
}

/// The largest source the fuzz test hands to `parse`. Its scratch is the same
/// size because a decoded value is never longer than the text it came from.
const fuzz_bytes = 192;

test "fuzz: any bytes parse or diagnose, never panic" {
    try testing.fuzz({}, fuzzAny, .{
        .corpus = &.{
            "A=1\n",
            "export A='x'\n# c\nB=\"y\\nz\"\n",
            "A = \"multi\nline\" # tail\n",
            "\xEF\xBB\xBFA=1\r\nB.c=2\r\n",
        },
    });
}

fn fuzzAny(_: void, smith: *testing.Smith) anyerror!void {
    var bytes: [fuzz_bytes]u8 = undefined;
    smith.bytes(&bytes);
    try checkParse(&bytes);

    // Map the same bytes onto the grammar's own alphabet, so the quoting,
    // comment, and escape paths are reached instead of stopping at the first
    // invalid key.
    const alphabet = "ABC_=1 \t\n\r#'\"\\export$";
    for (&bytes) |*byte| byte.* = alphabet[byte.* % alphabet.len];
    try checkParse(&bytes);
}

/// What any input must keep: no panic, every slice inside the buffer it came
/// from, entries in file order, and a failure whose position agrees with the
/// error that came with it.
fn checkParse(source: []const u8) !void {
    assert(source.len <= fuzz_bytes);
    var entries: [16]Entry = undefined;
    var scratch: [fuzz_bytes]u8 = undefined;
    var diagnostics: Diagnostics = undefined;
    if (parse(source, &entries, &scratch, .{ .diagnostics = &diagnostics })) |doc| {
        var previous_line: u32 = 0;
        for (doc.entries) |entry| {
            try testing.expect(within(source, entry.key));
            try testing.expect(within(source, entry.value) or within(&scratch, entry.value));
            try testing.expect(previous_line <= entry.line);
            // A key never spans lines.
            try testing.expectEqual(@as(usize, 0), mem.count(u8, entry.key, "\n"));
            previous_line = entry.line;
        }
        if (doc.entries.len != 0) {
            const last = doc.entries[doc.entries.len - 1];
            try testing.expectEqualStrings(last.value, doc.get(last.key).?);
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
        print("\ndotenv: {s} at line {d}, column {d}, offset {d}\n", .{
            diagnostics.message(),
            diagnostics.line,
            diagnostics.column,
            diagnostics.offset,
        });
        return error.UnexpectedDiagnostic;
    };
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

/// A lookup over a fixed table, for the expansion tests.
const Variable = struct {
    name: []const u8,
    value: []const u8,
};

const TestEnvironment = struct {
    variables: []const Variable,

    pub fn get(self: TestEnvironment, name: []const u8) ?[]const u8 {
        for (self.variables) |variable| {
            if (mem.eql(u8, variable.name, name)) return variable.value;
        }
        return null;
    }
};

const Pair = struct {
    key: []const u8,
    value: []const u8,
};

fn expectRuby(
    source: []const u8,
    entries: []Entry,
    scratch: []u8,
    expected: []const Pair,
) !void {
    var diagnostics: Diagnostics = undefined;
    const doc = parse(source, entries, scratch, .{
        .dialect = .ruby,
        .diagnostics = &diagnostics,
    }) catch {
        print("\ndotenv ruby: {s} at line {d}, column {d}, offset {d}\n", .{
            diagnostics.message(),
            diagnostics.line,
            diagnostics.column,
            diagnostics.offset,
        });
        return error.UnexpectedDiagnostic;
    };
    try testing.expectEqual(expected.len, doc.entries.len);
    for (expected, doc.entries) |want, got| {
        try testing.expectEqualStrings(want.key, got.key);
        if (!mem.eql(u8, want.value, got.value)) {
            print("\nkey {s}: expected {s}, got {s}\n", .{ want.key, want.value, got.value });
        }
        try testing.expectEqualStrings(want.value, got.value);
    }
}

fn expectRubyExpanded(
    source: []const u8,
    entries: []Entry,
    scratch: []u8,
    expanded: []u8,
    environment: anytype,
    expected: []const Pair,
) !void {
    var diagnostics: Diagnostics = undefined;
    const doc = parseExpanded(source, entries, scratch, expanded, environment, .{
        .dialect = .ruby,
        .diagnostics = &diagnostics,
    }) catch {
        print("\ndotenv ruby: {s} at line {d}, column {d}, offset {d}\n", .{
            diagnostics.message(),
            diagnostics.line,
            diagnostics.column,
            diagnostics.offset,
        });
        return error.UnexpectedDiagnostic;
    };
    try testing.expectEqual(expected.len, doc.entries.len);
    for (expected, doc.entries) |want, got| {
        try testing.expectEqualStrings(want.key, got.key);
        if (!mem.eql(u8, want.value, got.value)) {
            print("\nkey {s}: expected {s}, got {s}\n", .{ want.key, want.value, got.value });
        }
        try testing.expectEqualStrings(want.value, got.value);
    }
}

// The fixtures below come from direnv's `pkg/dotenv/parse_test.go` at
// v2.38.2, with the expected values checked against `direnv dotenv json`.
test "ruby dialect: direnv's exported and plain fixtures" {
    var entries: [16]Entry = undefined;
    var scratch: [256]u8 = undefined;

    try expectRuby(
        \\export OPTION_A=2
        \\export OPTION_B='\n' # foo
        \\#export OPTION_C=3
        \\export OPTION_D=
        \\export OPTION_E="foo"
        \\
    , &entries, &scratch, &.{
        .{ .key = "OPTION_A", .value = "2" },
        .{ .key = "OPTION_B", .value = "\\n" },
        .{ .key = "OPTION_D", .value = "" },
        .{ .key = "OPTION_E", .value = "foo" },
    });

    try expectRuby(
        \\OPTION_A=1
        \\OPTION_B=2
        \\OPTION_C= 3
        \\OPTION_D =4
        \\OPTION_E = 5
        \\OPTION_F=
        \\OPTION_G =
        \\SMTP_ADDRESS=smtp    # This is a comment
        \\
    , &entries, &scratch, &.{
        .{ .key = "OPTION_A", .value = "1" },
        .{ .key = "OPTION_B", .value = "2" },
        .{ .key = "OPTION_C", .value = "3" },
        .{ .key = "OPTION_D", .value = "4" },
        .{ .key = "OPTION_E", .value = "5" },
        .{ .key = "OPTION_F", .value = "" },
        .{ .key = "OPTION_G", .value = "" },
        .{ .key = "SMTP_ADDRESS", .value = "smtp" },
    });
}

test "ruby dialect: quoted and colon fixtures" {
    var entries: [16]Entry = undefined;
    var scratch: [256]u8 = undefined;

    try expectRuby(
        \\OPTION_A='1'
        \\OPTION_B='2'
        \\OPTION_C=''
        \\OPTION_D='\n'
        \\OPTION_E="1"
        \\OPTION_F="2"
        \\OPTION_G=""
        \\OPTION_H="\n"
        \\#OPTION_I="3"
        \\
    , &entries, &scratch, &.{
        .{ .key = "OPTION_A", .value = "1" },
        .{ .key = "OPTION_B", .value = "2" },
        .{ .key = "OPTION_C", .value = "" },
        .{ .key = "OPTION_D", .value = "\\n" },
        .{ .key = "OPTION_E", .value = "1" },
        .{ .key = "OPTION_F", .value = "2" },
        .{ .key = "OPTION_G", .value = "" },
        .{ .key = "OPTION_H", .value = "\n" },
    });

    try expectRuby("OPTION_A: 1\n" ++
        "OPTION_B: '2'\n" ++
        "OPTION_C: ''\n" ++
        "OPTION_D: '\\n'\n" ++
        "#OPTION_E: '333'\n" ++
        "OPTION_F: \n", &entries, &scratch, &.{
        .{ .key = "OPTION_A", .value = "1" },
        .{ .key = "OPTION_B", .value = "2" },
        .{ .key = "OPTION_C", .value = "" },
        .{ .key = "OPTION_D", .value = "\\n" },
        .{ .key = "OPTION_F", .value = "" },
    });
}

test "ruby dialect: keys, separators, and comments" {
    var entries: [16]Entry = undefined;
    var scratch: [256]u8 = undefined;

    try expectRuby(
        \\A.B=1
        \\1ABC=2
        \\...=3
        \\export  X.Y=4
        \\export =5
        \\A: b#c
        \\B=#c
        \\C=b # c
        \\D="b#c"
        \\
    , &entries, &scratch, &.{
        .{ .key = "A.B", .value = "1" },
        .{ .key = "1ABC", .value = "2" },
        .{ .key = "...", .value = "3" },
        .{ .key = "X.Y", .value = "4" },
        .{ .key = "export", .value = "5" },
        .{ .key = "A", .value = "b" },
        .{ .key = "B", .value = "" },
        .{ .key = "C", .value = "b" },
        .{ .key = "D", .value = "b#c" },
    });

    // The issue's literal `=` case: `#` ends an unquoted value anywhere.
    try expectRuby("A=b#c\n", &entries, &scratch, &.{
        .{ .key = "A", .value = "b" },
    });

    // A tab after `export` is whitespace to the prefix, as it is to direnv.
    try expectRuby("export\tX.Y=4\n", &entries, &scratch, &.{
        .{ .key = "X.Y", .value = "4" },
    });
}

test "ruby dialect: quotes are greedy and backtrack" {
    var entries: [16]Entry = undefined;
    var scratch: [256]u8 = undefined;

    // The regexp's `\'` is just `'`, so the value runs to the last quote that
    // leaves a valid trailer. A quote in a comment becomes part of the value.
    try expectRuby(
        \\A='x' 'y'
        \\B="x" "y"
        \\C='x'#c'd'
        \\D="x"#c"d"
        \\E='a b c'
        \\F="a b c"
        \\G='x'z
        \\H="x"z
        \\
    , &entries, &scratch, &.{
        .{ .key = "A", .value = "x' 'y" },
        .{ .key = "B", .value = "x\" \"y" },
        .{ .key = "C", .value = "x'#c'd" },
        .{ .key = "D", .value = "x\"#c\"d" },
        .{ .key = "E", .value = "a b c" },
        .{ .key = "F", .value = "a b c" },
        .{ .key = "G", .value = "'x'z" },
        .{ .key = "H", .value = "\"x\"z" },
    });

    // A quoted value with characters after the last quote is not an
    // assignment; the unquoted form has no space to fall back to.
    var diagnostics: Diagnostics = undefined;
    try testing.expectError(error.InvalidLine, parse("A='x' y\n", &entries, &scratch, .{
        .dialect = .ruby,
        .diagnostics = &diagnostics,
    }));
    try testing.expectEqual(@as(u32, 1), diagnostics.line);
}

test "ruby dialect: double-quote escapes" {
    var entries: [16]Entry = undefined;
    var scratch: [256]u8 = undefined;

    try expectRuby(
        \\A="\n"
        \\B="\\n"
        \\C="\t"
        \\D="\\"
        \\E="\q"
        \\F="\$"
        \\G="\\$FOO"
        \\H="\r"
        \\I="a\nb\rc"
        \\
    , &entries, &scratch, &.{
        .{ .key = "A", .value = "\n" },
        .{ .key = "B", .value = "\n" },
        .{ .key = "C", .value = "t" },
        .{ .key = "D", .value = "\\\"\nE=\"q" },
        .{ .key = "F", .value = "\\$" },
        .{ .key = "G", .value = "\\$FOO" },
        .{ .key = "H", .value = "\r" },
        .{ .key = "I", .value = "a\nb\rc" },
    });
}

test "ruby dialect: multiline values" {
    var entries: [16]Entry = undefined;
    var scratch: [512]u8 = undefined;

    try expectRuby(
        "MULTILINE=\"line1\nline2\nline3\"\nSINGLE=one",
        &entries,
        &scratch,
        &.{
            .{ .key = "MULTILINE", .value = "line1\nline2\nline3" },
            .{ .key = "SINGLE", .value = "one" },
        },
    );

    // A run of line breaks collapses to one, so a blank line inside a quoted
    // value becomes a single newline, as direnv's `[\r\n]+` split does.
    try expectRuby(
        "A=\"x\n\n\ny\"\nB=2\n",
        &entries,
        &scratch,
        &.{
            .{ .key = "A", .value = "x\ny" },
            .{ .key = "B", .value = "2" },
        },
    );

    // The closing line is detected by its trimmed suffix; a trailing comment
    // keeps the value open and the file fails at EOF.
    var diagnostics: Diagnostics = undefined;
    try testing.expectError(error.UnterminatedQuote, parse(
        "A=\"x\ny\" # c\nB=2\n",
        &entries,
        &scratch,
        .{ .dialect = .ruby, .diagnostics = &diagnostics },
    ));
    try testing.expectEqual(@as(u32, 1), diagnostics.line);

    // A multiline assignment whose key or trailer does not fit is skipped
    // silently, exactly as direnv skips it.
    try expectRuby(
        "A-B=\"x\ny\"\nC=3\n",
        &entries,
        &scratch,
        &.{.{ .key = "C", .value = "3" }},
    );
}

test "ruby dialect: line endings and invalid lines" {
    var entries: [16]Entry = undefined;
    var scratch: [256]u8 = undefined;

    try expectRuby(
        "A=1\r\nB=2\r\nC=\"x\r\ny\"\r\n",
        &entries,
        &scratch,
        &.{
            .{ .key = "A", .value = "1" },
            .{ .key = "B", .value = "2" },
            .{ .key = "C", .value = "x\ny" },
        },
    );

    try expectRuby(
        "A=1\rB=2\rC=\"x\ry\"\r",
        &entries,
        &scratch,
        &.{
            .{ .key = "A", .value = "1" },
            .{ .key = "B", .value = "2" },
            .{ .key = "C", .value = "x\ny" },
        },
    );

    var diagnostics: Diagnostics = undefined;
    try testing.expectError(error.InvalidLine, parse("A=b c\n", &entries, &scratch, .{
        .dialect = .ruby,
        .diagnostics = &diagnostics,
    }));
    try testing.expectEqual(@as(u32, 1), diagnostics.line);
    try testing.expectEqual(@as(u32, 1), diagnostics.column);

    // A hyphen is not a key byte, and a BOM is not leading whitespace.
    try testing.expectError(error.InvalidLine, parse("A-B=1\n", &entries, &scratch, .{
        .dialect = .ruby,
        .diagnostics = &diagnostics,
    }));
    try testing.expectEqual(@as(u32, 1), diagnostics.line);
    try testing.expectError(error.InvalidLine, parse("\xEF\xBB\xBFA=1\n", &entries, &scratch, .{
        .dialect = .ruby,
        .diagnostics = &diagnostics,
    }));
    try testing.expectEqual(@as(u32, 1), diagnostics.line);
}

test "ruby dialect: expansion" {
    var entries: [32]Entry = undefined;
    var scratch: [1024]u8 = undefined;
    var expanded: [4096]u8 = undefined;
    const environment: TestEnvironment = .{ .variables = &.{
        .{ .name = "FOO", .value = "foo" },
        .{ .name = "EMPTY", .value = "" },
        .{ .name = "-", .value = "dash" },
        .{ .name = "12", .value = "twelve" },
    } };

    try expectRubyExpanded(
        \\A=$FOO
        \\B="$FOO"
        \\C=${FOO}
        \\D="${FOO}"
        \\E='$FOO'
        \\F=$FOO/bar
        \\G=${FOO:-fallback}
        \\H=${MISSING:-fallback}
        \\I=${EMPTY:-fallback}
        \\J=${MISSING}
        \\K=$-
        \\L=${12}
        \\M=$$
        \\N=${}
        \\O=${FOO
        \\P=\$FOO
        \\Q="\\$FOO"
        \\R='\$FOO'
        \\S=$A/$B
        \\T=${A:-x}
        \\
    , &entries, &scratch, &expanded, environment, &.{
        .{ .key = "A", .value = "foo" },
        .{ .key = "B", .value = "foo" },
        .{ .key = "C", .value = "foo" },
        .{ .key = "D", .value = "foo" },
        .{ .key = "E", .value = "$FOO" },
        .{ .key = "F", .value = "foo/bar" },
        .{ .key = "G", .value = "foo" },
        .{ .key = "H", .value = "fallback" },
        .{ .key = "I", .value = "fallback" },
        .{ .key = "J", .value = "" },
        .{ .key = "K", .value = "dash" },
        .{ .key = "L", .value = "twelve" },
        .{ .key = "M", .value = "" },
        .{ .key = "N", .value = "" },
        .{ .key = "O", .value = "FOO" },
        .{ .key = "P", .value = "$FOO" },
        .{ .key = "Q", .value = "$FOO" },
        .{ .key = "R", .value = "\\$FOO" },
        .{ .key = "S", .value = "foo/foo" },
        .{ .key = "T", .value = "foo" },
    });
}

test "expand rejects a strict document" {
    var entries: [4]Entry = undefined;
    var scratch: [64]u8 = undefined;
    var expanded: [64]u8 = undefined;
    const environment: TestEnvironment = .{ .variables = &.{
        .{ .name = "HOME", .value = "/home/example" },
    } };

    // The strict grammar decodes its own escapes and has no quote metadata
    // for expansion. A value that would expand is refused, not guessed at.
    var doc = try parse("A=$HOME\n", &entries, &scratch, .{ .dialect = .strict });
    try testing.expectEqualStrings("$HOME", doc.get("A").?);
    try testing.expectError(error.WrongDialect, expand(&doc, &expanded, environment));

    // The double-quoted `\$` form is the one that used to slip through.
    var escaped = try parse("A=\"\\$HOME\"\n", &entries, &scratch, .{ .dialect = .strict });
    try testing.expectError(error.WrongDialect, expand(&escaped, &expanded, environment));

    // An unquoted `\$` keeps the backslash in the strict grammar.
    var bare = try parse("A=\\$HOME\n", &entries, &scratch, .{ .dialect = .strict });
    try testing.expectEqualStrings("\\$HOME", bare.get("A").?);
    try testing.expectError(error.WrongDialect, expand(&bare, &expanded, environment));

    try testing.expectError(error.WrongDialect, parseExpanded(
        "A=$HOME\n",
        &entries,
        &scratch,
        &expanded,
        environment,
        .{ .dialect = .strict },
    ));
}

test "expand is a layer: parse then expand equals parseExpanded" {
    const source =
        \\A=1
        \\B=$A/x
        \\C='$A'
        \\D=${MISSING:-d}
        \\
    ;
    const environment: TestEnvironment = .{ .variables = &.{} };
    var entries: [8]Entry = undefined;
    var other: [8]Entry = undefined;
    var scratch: [256]u8 = undefined;
    var other_scratch: [256]u8 = undefined;
    var expanded: [256]u8 = undefined;
    var other_expanded: [256]u8 = undefined;

    const composed = try parseExpanded(
        source,
        &entries,
        &scratch,
        &expanded,
        environment,
        .{ .dialect = .ruby },
    );
    var parsed = try parse(source, &other, &other_scratch, .{ .dialect = .ruby });
    try testing.expectEqualStrings("$A/x", parsed.get("B").?);
    try expand(&parsed, &other_expanded, environment);

    try testing.expectEqual(composed.entries.len, parsed.entries.len);
    for (composed.entries, parsed.entries) |left, right| {
        try testing.expectEqualStrings(left.key, right.key);
        try testing.expectEqualStrings(left.value, right.value);
        try testing.expectEqual(left.quote, right.quote);
    }
    try testing.expectEqualStrings("1", composed.get("A").?);
    try testing.expectEqualStrings("1/x", composed.get("B").?);
    try testing.expectEqualStrings("$A", composed.get("C").?);
    try testing.expectEqualStrings("d", composed.get("D").?);
}

test "ruby dialect: caller capacity" {
    var entries: [1]Entry = undefined;
    var scratch: [64]u8 = undefined;

    var diagnostics: Diagnostics = undefined;
    try testing.expectError(error.EntriesFull, parse("A=1\nB=2\n", &entries, &scratch, .{
        .dialect = .ruby,
        .diagnostics = &diagnostics,
    }));
    try testing.expectEqual(@as(u32, 2), diagnostics.line);

    // A multiline value is joined in scratch before it is parsed, so a
    // scratch that fits the source can still be too small for the join.
    var none: [0]u8 = undefined;
    var many: [4]Entry = undefined;
    try testing.expectError(error.ScratchFull, parse("A=\"x\ny\"\n", &many, &none, .{
        .dialect = .ruby,
        .diagnostics = &diagnostics,
    }));
    try testing.expectEqual(@as(u32, 1), diagnostics.line);

    // A double-quoted value with no escape stays a slice of the source.
    const plain = try parse("A=\"plain\"\n", &many, &none, .{ .dialect = .ruby });
    try testing.expectEqualStrings("plain", plain.get("A").?);
}

/// The largest source the ruby fuzz test hands to `parse`. Its scratch holds
/// the multiline join and the decoded value.
const ruby_fuzz_bytes = 192;

test "fuzz: ruby dialect parses or diagnoses, never panics" {
    try testing.fuzz({}, fuzzRuby, .{
        .corpus = &.{
            "A=1\n",
            "export A='x'\n# c\nB=\"y\\nz\"\n",
            "A: b#c\nB.C=2\n",
            "A=\"multi\nline\"\nB=$A/x\n",
            "A=\"x\n\n\ny\"\n",
            "A='x' y\n",
            "A=\"\\q\"\n",
            "A=\"x\ny\" # c\n",
        },
    });
}

fn fuzzRuby(_: void, smith: *testing.Smith) anyerror!void {
    var bytes: [ruby_fuzz_bytes]u8 = undefined;
    smith.bytes(&bytes);
    try checkRuby(&bytes);

    const alphabet = "ABC_.=1 :#\"'\\\\$\t\n\r{}-" ++ "export";
    for (&bytes) |*byte| byte.* = alphabet[byte.* % alphabet.len];
    try checkRuby(&bytes);
}

fn checkRuby(source: []const u8) !void {
    assert(source.len <= ruby_fuzz_bytes);
    var entries: [16]Entry = undefined;
    var scratch: [ruby_fuzz_bytes * 2]u8 = undefined;
    var expanded: [ruby_fuzz_bytes * 4]u8 = undefined;
    var diagnostics: Diagnostics = undefined;
    const environment: TestEnvironment = .{ .variables = &.{
        .{ .name = "A", .value = "alpha" },
        .{ .name = "B", .value = "" },
    } };

    if (parse(source, &entries, &scratch, .{
        .dialect = .ruby,
        .diagnostics = &diagnostics,
    })) |parsed| {
        var doc = parsed;
        for (doc.entries) |entry| {
            try testing.expect(within(source, entry.key) or within(&scratch, entry.key));
            try testing.expect(within(source, entry.value) or within(&scratch, entry.value));
            try testing.expect(entry.line >= 1);
        }
        expand(&doc, &expanded, environment) catch |problem| {
            try testing.expectEqual(error.ScratchFull, problem);
            return;
        };
        for (doc.entries) |entry| {
            try testing.expect(
                within(source, entry.value) or
                    within(&scratch, entry.value) or
                    within(&expanded, entry.value),
            );
        }
    } else |problem| {
        try testing.expectEqual(problem, diagnostics.problem);
        try testing.expect(diagnostics.offset <= source.len);
        try testing.expect(diagnostics.line >= 1);
        try testing.expect(diagnostics.column >= 1);
    }
}

test {
    testing.refAllDecls(@This());
}
