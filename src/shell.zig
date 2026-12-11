//! Quote byte strings as words for a shell.
//!
//! A program that emits shell text — an `export` line for `eval`, a command
//! for `sh -c` — turns arbitrary bytes into words the shell reads back
//! unchanged. One byte outside a word's quoting is code, so this mapping is
//! the whole correctness story for generated shell text.
//!
//! `quote` writes one word to an `Io.Writer` without allocating. `Dialect`
//! selects the spelling:
//!
//! - `.posix` is single quotes for `sh`, dash, ash, ksh, bash, and zsh. It is
//!   the portable form: a byte outside the bare set stays inside one pair of
//!   single quotes, and a single quote ends the quote and is escaped.
//! - `.bash` is `$'...'` ANSI-C quoting for bash and zsh, byte-identical to
//!   direnv's `BashEscape`. Control bytes, DEL, and bytes above ASCII are
//!   spelled `\xNN`, so the output is one line of ASCII.
//! - `.fish` is fish's single-quoted form, byte-identical to direnv's
//!   `FishEscape`. Fish has no `$'...'`, so a control byte, DEL, or a byte
//!   above ASCII ends the quote and is spelled `\Xnn` between two empty
//!   quotes.
//!
//! The bare classes differ per dialect and are not obvious: `.bash` leaves
//! lowercase letters out, so a lowercase byte forces the `$'...'` wrapper, and
//! `.fish` quotes everything. The `.bash` and `.fish` class tables are
//! direnv's, checked against the shells by `docs/slop/shell-quote/`; the
//! `.posix` table is Python's `shlex.quote` set.
//!
//! A shell word cannot carry a NUL byte. The dialect that has a spelling for
//! it writes one, and the shell drops the rest of the value or the byte; a
//! caller that quotes a value containing NUL does not get the value back.
//!
//! `expand` is the other direction. It reads the `$name`, `${name}`, `$$`,
//! and `$-` references a shell expands, as a scan for one reference and a
//! writer that substitutes every reference through a caller-supplied lookup.
//! It allocates nothing and does not know what a name means; the caller
//! decides the value.
//!
//! Fish stores `PATH` as a list, not a colon-separated scalar. Splitting a
//! value on `:` is the caller's policy: this module quotes one word, and what
//! a word means to a variable stays with the caller.

const std = @import("std");
const Io = std.Io;
const testing = std.testing;

/// Vector width for the copy scan, capped at 16 bytes: one native 128-bit
/// register (NEON / SSE) without SVE or 256-bit split-vector latency on short
/// words. Null on scalar targets. The scans in `json` use the same cap for
/// the same reason.
const simd_width: ?comptime_int = if (std.simd.suggestVectorLength(u8)) |suggested|
    @min(suggested, 16)
else
    null;

const Chunk = if (simd_width) |width| @Vector(width, u8) else void;

/// Shell-style parameter substitution: `next` scans one `$name`, `${name}`,
/// `$$`, or `$-` reference, and `write` substitutes every reference in a
/// string through a caller-supplied lookup. The scan is Go's `os.Expand`.
pub const expand = @import("shell/expand.zig");

/// The shell whose syntax `quote` writes.
pub const Dialect = enum {
    /// POSIX `sh`: single quotes, `'\''` for a quote, and every other byte
    /// inside the quote as written. dash, ash, ksh, bash, and zsh accept it.
    posix,
    /// bash and zsh: `$'...'` ANSI-C quoting, byte-identical to direnv.
    bash,
    /// fish: single quotes, with `\Xnn` outside the quote for control bytes
    /// and bytes above ASCII. Byte-identical to direnv.
    fish,
};

/// Write `bytes` as one shell word.
///
/// A value whose bytes are all bare is written unchanged. Every other value
/// is quoted, escaped, or both, and the dialect decides which: the result is
/// the bytes the shell reads back as the same word.
///
/// Nothing is allocated and nothing is buffered: the output is `w`'s. A value
/// with no escapes copies in one write, and the wrapper is one write on each
/// side, so quoting a short value is a few calls to `w`. The only error is
/// `w`'s `error.WriteFailed`.
pub fn quote(dialect: Dialect, w: *Io.Writer, bytes: []const u8) Io.Writer.Error!void {
    if (bytes.len == 0) return w.writeAll("''");
    return switch (dialect) {
        .posix => quoteWith(posix_style, w, bytes),
        .bash => quoteWith(bash_style, w, bytes),
        .fish => quoteWith(fish_style, w, bytes),
    };
}

/// One quoted word, for a `{f}` format string. `word` builds it.
///
/// This is a convenience over `quote` and writes through it:
///
/// ```zig
/// try w.print("export FOO={f};", .{shell.word(.bash, value)});
/// ```
pub const Word = struct {
    /// The shell syntax the word is written in.
    dialect: Dialect,
    /// The bytes to quote, borrowed for the duration of the write.
    bytes: []const u8,

    /// Write the word through `quote`.
    pub fn format(self: *const Word, w: *Io.Writer) Io.Writer.Error!void {
        return quote(self.dialect, w, self.bytes);
    }
};

/// Bind `bytes` as a shell word for a `{f}` format string.
pub fn word(dialect: Dialect, bytes: []const u8) Word {
    return .{ .dialect = dialect, .bytes = bytes };
}

/// A byte that continues an identifier-like name in shell source:
/// `[A-Za-z0-9_.]`. A name runs through `.`, so `realpath.dirname` is one
/// name, and a scan for `source` does not match inside `source_env`.
///
/// Pass it to `mem.findWord` or `mem.tokenizeWords` when the text is shell
/// source. It is wider than the class `expand` uses for a variable name: a
/// name in source can contain a dot, a variable name cannot.
pub fn isNameByte(byte: u8) bool {
    return std.ascii.isAlphanumeric(byte) or byte == '_' or byte == '.';
}

/// How one byte is written inside a word.
const Class = enum {
    /// Stands alone outside any quote.
    bare,
    /// Copied as written inside the quote.
    plain,
    /// A backslash before the byte, inside the quote.
    backslash,
    /// `\t`, `\n`, or `\r`.
    named,
    /// `\xNN`, or `\XNN` in fish.
    hex,
};

/// One dialect's spelling: the byte classes, the quote delimiters, and where
/// the quote has to end for an escape that the dialect cannot spell inside it.
const Style = struct {
    table: [256]Class,
    open: []const u8,
    close: []const u8,
    /// Whether an all-bare value can be written with no quotes at all.
    raw: bool,
    /// Whether the quote ends around a backslash escape. POSIX single quotes
    /// cannot hold a quote, so the escape sits between two quoted runs.
    break_backslash: bool = false,
    /// Whether the quote ends around a named or hex escape. Fish has no
    /// `$'...'`, so the escape sits between two quoted runs.
    break_escapes: bool = false,
    /// The bytes the copy scan stops on, as a vector predicate. Every class
    /// other than bare and plain is an escape.
    escapes: Escapes,
    /// The bare set, as a vector predicate, for the raw fast path.
    bare: Bare,
    /// The letter after the backslash in a hex escape.
    hex_letter: u8 = 'x',
};

const Escapes = enum {
    /// Only a single quote. Every other byte copies inside a POSIX quote.
    quote_only,
    /// Control bytes, a quote, a backslash, DEL, and bytes above ASCII. The
    /// exact set direnv escapes for bash and fish.
    controls_quote_backslash,
};

const Bare = enum {
    /// ASCII alphanumerics and `_@%+=:,./-`.
    posix,
    /// `,` through `9`, `@` through `Z`, and `_`.
    bash,
    /// Fish has no raw form, so the scan never runs.
    none,
};

const posix_style: Style = .{
    .table = table(.posix),
    .open = "'",
    .close = "'",
    .raw = true,
    .break_backslash = true,
    .escapes = .quote_only,
    .bare = .posix,
};

const bash_style: Style = .{
    .table = table(.bash),
    .open = "$'",
    .close = "'",
    .raw = true,
    .escapes = .controls_quote_backslash,
    .bare = .bash,
};

const fish_style: Style = .{
    .table = table(.fish),
    .open = "'",
    .close = "'",
    .raw = false,
    .break_escapes = true,
    .escapes = .controls_quote_backslash,
    .bare = .none,
    .hex_letter = 'X',
};

fn quoteWith(comptime style: Style, w: *Io.Writer, bytes: []const u8) Io.Writer.Error!void {
    // The worst case bounds the room a direct write needs: six bytes per input
    // byte (fish spells a hex escape as `''\Xnn''`) plus three for the
    // wrapper. When the writer's buffer holds that, the whole word lands
    // there with no call per escape. Otherwise each piece goes through the
    // writer, which is still a handful of calls per word.
    if (w.buffer.len - w.end >= 6 * bytes.len + 3) {
        var sink: Direct = .{ .buffer = w.buffer, .end = w.end };
        try quoteInto(style, &sink, bytes);
        w.end = sink.end;
        return;
    }
    var sink: Stream = .{ .writer = w };
    try quoteInto(style, &sink, bytes);
}

fn quoteInto(comptime style: Style, sink: anytype, bytes: []const u8) Io.Writer.Error!void {
    if (style.raw and findCopyEnd(style, bytes, false) == bytes.len) {
        return sink.writeAll(bytes);
    }
    try sink.writeAll(style.open);
    var i: usize = 0;
    while (i < bytes.len) {
        const run = findCopyEnd(style, bytes[i..], true);
        try sink.writeAll(bytes[i .. i + run]);
        i += run;
        if (i == bytes.len) break;
        try writeEscape(style, sink, bytes[i]);
        i += 1;
    }
    try sink.writeAll(style.close);
}

/// The bytes from the start of `bytes` that the body copies as written.
///
/// With `escape_only`, every bare and plain byte copies. Without it, only a
/// bare byte copies, which is the test for a value that needs no quote.
fn findCopyEnd(comptime style: Style, bytes: []const u8, comptime escape_only: bool) usize {
    var i: usize = 0;
    if (comptime simd_width) |width| {
        while (i + width <= bytes.len) : (i += width) {
            const chunk: Chunk = bytes[i..][0..width].*;
            const copies = if (escape_only) isCopyVec(style, chunk) else isBareVec(style, chunk);
            if (!copies) break;
        }
    }
    while (i < bytes.len) : (i += 1) {
        const class = style.table[bytes[i]];
        if (escape_only) {
            if (!isCopy(class)) return i;
        } else if (class != .bare) return i;
    }
    return i;
}

fn isCopyVec(comptime style: Style, chunk: Chunk) bool {
    if (comptime simd_width == null) unreachable;
    return switch (style.escapes) {
        .quote_only => @reduce(.And, chunk != @as(Chunk, @splat('\''))),
        .controls_quote_backslash => @reduce(.And, (chunk >= @as(Chunk, @splat(0x20))) &
            (chunk < @as(Chunk, @splat(0x7f))) &
            (chunk != @as(Chunk, @splat('\''))) &
            (chunk != @as(Chunk, @splat('\\')))),
    };
}

fn isBareVec(comptime style: Style, chunk: Chunk) bool {
    if (comptime simd_width == null) unreachable;
    return switch (style.bare) {
        .posix => @reduce(.And, inRange(chunk, '0', '9') |
            inRange(chunk, 'A', 'Z') |
            inRange(chunk, 'a', 'z') |
            eq(chunk, '_') |
            eq(chunk, '@') |
            eq(chunk, '%') |
            eq(chunk, '+') |
            eq(chunk, '=') |
            eq(chunk, ':') |
            eq(chunk, ',') |
            eq(chunk, '.') |
            eq(chunk, '/') |
            eq(chunk, '-')),
        .bash => @reduce(.And, inRange(chunk, ',', '9') |
            inRange(chunk, '@', 'Z') |
            eq(chunk, '_')),
        .none => false,
    };
}

inline fn inRange(chunk: Chunk, low: u8, high: u8) @Vector(simd_width.?, bool) {
    return (chunk >= @as(Chunk, @splat(low))) & (chunk <= @as(Chunk, @splat(high)));
}

inline fn eq(chunk: Chunk, byte: u8) @Vector(simd_width.?, bool) {
    return chunk == @as(Chunk, @splat(byte));
}

fn isCopy(class: Class) bool {
    return switch (class) {
        .bare, .plain => true,
        .backslash, .named, .hex => false,
    };
}

fn writeEscape(comptime style: Style, sink: anytype, byte: u8) Io.Writer.Error!void {
    const class = style.table[byte];
    const breaks = switch (class) {
        .backslash => style.break_backslash,
        .named, .hex => style.break_escapes,
        .bare, .plain => unreachable,
    };
    if (breaks) try sink.writeAll(style.close);
    switch (class) {
        .backslash => try sink.writeAll(&[2]u8{ '\\', byte }),
        .named => try sink.writeAll(switch (byte) {
            '\t' => "\\t",
            '\n' => "\\n",
            '\r' => "\\r",
            else => unreachable,
        }),
        .hex => {
            const digits = "0123456789abcdef";
            try sink.writeAll(&[4]u8{
                '\\',
                style.hex_letter,
                digits[byte >> 4],
                digits[byte & 0x0f],
            });
        },
        .bare, .plain => unreachable,
    }
    if (breaks) try sink.writeAll(style.open);
}

/// A writable region of the writer's own buffer. The caller reserves the
/// worst case before the first byte, so `writeAll` cannot overflow.
const Direct = struct {
    buffer: []u8,
    end: usize,

    fn writeAll(self: *Direct, bytes: []const u8) Io.Writer.Error!void {
        @memcpy(self.buffer[self.end..][0..bytes.len], bytes);
        self.end += bytes.len;
    }
};

/// The fallback when the writer's buffer is too small for the worst case:
/// every piece is a writer call.
const Stream = struct {
    writer: *Io.Writer,

    fn writeAll(self: *Stream, bytes: []const u8) Io.Writer.Error!void {
        try self.writer.writeAll(bytes);
    }
};

fn table(comptime dialect: Dialect) [256]Class {
    var out: [256]Class = undefined;
    for (0..256) |byte| out[byte] = classify(dialect, @intCast(byte));
    return out;
}

fn classify(comptime dialect: Dialect, byte: u8) Class {
    return switch (dialect) {
        .posix => classifyPosix(byte),
        .bash => classifyBash(byte),
        .fish => classifyFish(byte),
    };
}

/// The bare set every POSIX shell accepts: ASCII alphanumerics and
/// `_@%+=:,./-`, the set Python's `shlex.quote` leaves unquoted.
fn classifyPosix(byte: u8) Class {
    return switch (byte) {
        'A'...'Z', 'a'...'z', '0'...'9' => .bare,
        '_', '@', '%', '+', '=', ':', ',', '.', '/', '-' => .bare,
        '\'' => .backslash,
        else => .plain,
    };
}

/// direnv's `BashEscape` classes, byte for byte. A lowercase letter is legal
/// inside `$'...'` but is not bare, so a value like `/nix/store` takes the
/// wrapper.
fn classifyBash(byte: u8) Class {
    return switch (byte) {
        0x06 => .hex,
        0x09, 0x0a, 0x0d => .named,
        0x00...0x05, 0x07, 0x08, 0x0b, 0x0c, 0x0e...0x1f => .hex,
        0x20...0x26 => .plain,
        '\'' => .backslash,
        0x28...0x2b => .plain,
        ','...'/' => .bare,
        '0'...'9' => .bare,
        ':'...'?' => .plain,
        '@' => .bare,
        'A'...'Z' => .bare,
        '[' => .plain,
        '\\' => .backslash,
        ']', '^' => .plain,
        '_' => .bare,
        '`' => .plain,
        'a'...'z' => .plain,
        '{'...'~' => .plain,
        0x7f...0xff => .hex,
    };
}

/// direnv's `FishEscape` classes. Fish single quotes hold every printable
/// byte except a quote and a backslash; those two take a backslash inside the
/// quote, and everything else outside ASCII ends the quote for a `\Xnn`.
fn classifyFish(byte: u8) Class {
    return switch (byte) {
        0x09, 0x0a, 0x0d => .named,
        0x00...0x08, 0x0b, 0x0c, 0x0e...0x1f => .hex,
        '\'' => .backslash,
        0x20...0x26, 0x28...0x5b, 0x5d...0x7e => .plain,
        '\\' => .backslash,
        0x7f...0xff => .hex,
    };
}

fn expectQuote(dialect: Dialect, input: []const u8, expected: []const u8) !void {
    var buffer: [1024]u8 = undefined;
    var w: Io.Writer = .fixed(&buffer);
    try quote(dialect, &w, input);
    try testing.expectEqualStrings(expected, w.buffered());
}

test quote {
    // Empty input is one explicit empty word in every dialect.
    for ([_]Dialect{ .posix, .bash, .fish }) |dialect| {
        try expectQuote(dialect, "", "''");
    }

    // A value of bare bytes is written unchanged.
    try expectQuote(.posix, "ABC_0123-@%+=:,./", "ABC_0123-@%+=:,./");
    try expectQuote(.bash, "ABC_0123-@,./", "ABC_0123-@,./");

    // bash: lowercase takes the ANSI-C wrapper, and the class boundaries
    // around commas and underscores stay bare.
    try expectQuote(.bash, "bar", "$'bar'");
    try expectQuote(.bash, "/nix/store", "$'/nix/store'");
    try expectQuote(.bash, "a b", "$'a b'");
    try expectQuote(.bash, "a\"b", "$'a\"b'");
    try expectQuote(.bash, "a$b", "$'a$b'");
    try expectQuote(.bash, "a`b", "$'a`b'");
    try expectQuote(.bash, "a;b", "$'a;b'");
    try expectQuote(.bash, "a{b}", "$'a{b}'");
    try expectQuote(.bash, "@,./_AZ", "@,./_AZ");

    try expectQuote(.bash, "a'b", "$'a\\'b'");
    try expectQuote(.bash, "a\\b", "$'a\\\\b'");
    try expectQuote(.bash, "a\nb", "$'a\\nb'");
    try expectQuote(.bash, "a\tb", "$'a\\tb'");
    try expectQuote(.bash, "a\rb", "$'a\\rb'");
    try expectQuote(.bash, "\x01", "$'\\x01'");
    try expectQuote(.bash, "\x06", "$'\\x06'");
    try expectQuote(.bash, "\x7f", "$'\\x7f'");
    try expectQuote(.bash, "\xc3\xa9", "$'\\xc3\\xa9'");
    try expectQuote(.bash, "a\x00b", "$'a\\x00b'");

    // POSIX: one pair of quotes; a quote ends it, is escaped, and a new pair
    // opens. Control bytes and bytes above ASCII stay inside the quote.
    try expectQuote(.posix, "a b", "'a b'");
    try expectQuote(.posix, "$HOME", "'$HOME'");
    try expectQuote(.posix, "a!b", "'a!b'");
    try expectQuote(.posix, "it's", "'it'\\''s'");
    try expectQuote(.posix, "a\\b", "'a\\b'");
    try expectQuote(.posix, "a\nb", "'a\nb'");
    try expectQuote(.posix, "\xc3\xa9", "'\xc3\xa9'");

    // fish: always quoted, backslash inside the quote, and control or
    // non-ASCII bytes between two quoted runs.
    try expectQuote(.fish, "ABC", "'ABC'");
    try expectQuote(.fish, "a b", "'a b'");
    try expectQuote(.fish, "it's", "'it\\'s'");
    try expectQuote(.fish, "a\\b", "'a\\\\b'");
    try expectQuote(.fish, "one\ntwo", "'one'\\n'two'");
    try expectQuote(.fish, "a\tb", "'a'\\t'b'");
    try expectQuote(.fish, "\x01", "''\\X01''");
    try expectQuote(.fish, "\x7f", "''\\X7f''");
    try expectQuote(.fish, "\xc3\xa9", "''\\Xc3''\\Xa9''");
    try expectQuote(.fish, "a\x00b", "'a'\\X00'b'");
}

test isNameByte {
    for ([_]u8{ 'a', 'Z', '0', '9', '_', '.' }) |byte| {
        try testing.expect(isNameByte(byte));
    }
    for ([_]u8{ ' ', '-', '/', '$', '\n', 0xc3, 0 }) |byte| {
        try testing.expect(!isNameByte(byte));
    }
}

test "a full writer reports WriteFailed" {
    var buffer: [2]u8 = undefined;
    var w: Io.Writer = .fixed(&buffer);
    try testing.expectError(error.WriteFailed, quote(.bash, &w, "abc"));
}

test "the streaming path matches the direct path" {
    // A four-byte writer buffer fails the worst-case reservation, so every
    // case takes the writer-call path. Both paths must write the same bytes.
    const cases = [_][]const u8{
        "ABC",
        "a b",
        "it's",
        "a\\b",
        "one\ntwo",
        "\x01\x06\x7f\xc3\xa9",
        "/nix/store/9f0j4q2m7c3v1b8n6x5z-zig-0.17.1/bin",
    };
    for ([_]Dialect{ .posix, .bash, .fish }) |dialect| {
        for (cases) |bytes| {
            var small: Io.Writer.Allocating = try .initCapacity(testing.allocator, 4);
            defer small.deinit();
            try quote(dialect, &small.writer, bytes);

            var buffer: [512]u8 = undefined;
            var big: Io.Writer = .fixed(&buffer);
            try quote(dialect, &big, bytes);

            try testing.expectEqualStrings(big.buffered(), small.writer.buffered());
        }
    }
}

test word {
    var quoted_buffer: [64]u8 = undefined;
    var formatted_buffer: [64]u8 = undefined;
    var quoted: Io.Writer = .fixed(&quoted_buffer);
    var formatted: Io.Writer = .fixed(&formatted_buffer);
    try quote(.fish, &quoted, "x y'\xc3\xa9");
    try formatted.print("{f}", .{word(.fish, "x y'\xc3\xa9")});
    try testing.expectEqualStrings(quoted.buffered(), formatted.buffered());
}
