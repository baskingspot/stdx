//! Shell-style parameter substitution: the `$name`, `${name}`, `$$`, and
//! `$-` references a shell expands, as a pure scan plus a writer that
//! substitutes through a caller-supplied lookup.
//!
//! A format that carries variable references needs the reference syntax and
//! nothing else: where a name starts, what it is called, and how many bytes it
//! spans. `next` answers that for one reference, with no allocation and no
//! environment. `write` runs the scan over a whole string and asks `get` for
//! each name, so the caller decides what a name means — an environment, an
//! earlier assignment in the same file, a table — while the syntax lives in
//! one place.
//!
//! An unknown name stays as written. An empty or unterminated braced
//! reference has no name, so `write` skips the lookup.

const std = @import("std");
const ascii = std.ascii;
const mem = std.mem;
const testing = std.testing;

/// One `$` reference in a string.
pub const Name = struct {
    /// The bytes between the `$` and the end of the reference, without braces.
    /// Empty when the scan found no name: a `$` before a byte that cannot
    /// start one, or a `${` with an empty or unterminated body.
    name: []const u8,
    /// The bytes a caller advances past to reach the byte after the reference,
    /// dollar included: 4 for `$FOO`, 6 for `${FOO}`, 2 for `$$`, and 1 for
    /// a `$` before a byte that cannot start a name.
    consumed: usize,
};

/// Scan the bytes after a `$` for one reference.
///
/// Returns null when the string ends at the dollar, so a trailing `$` has no
/// reference to advance past. Otherwise the reference starts at that dollar,
/// spans `consumed` bytes, and the caller resumes at `consumed`.
///
/// The name is a braced body, so `${A:-fallback}` names `A:-fallback` and what
/// a `:-` means stays with the caller; a run of ASCII letters, digits, and
/// underscores, so `$FOO.bar` names `FOO`; or one of the special bytes
/// `* # $ @ ! ? - 0` to `9`, alone or in braces, so `$-` and `${-}` both name
/// `-`.
///
/// `${}` consumes all three bytes. An unclosed `${` consumes only two,
/// but `next` searches the rest of `s` for `}`. A loop that calls `next`
/// at each unclosed `${` takes quadratic time. `write` remembers the first
/// failed search.
pub fn next(s: []const u8) ?Name {
    var unclosed = false;
    return scan(s, &unclosed);
}

fn scan(s: []const u8, unclosed: *bool) ?Name {
    if (s.len == 0) return null;
    if (s[0] == '{') {
        if (!unclosed.*) {
            // A short name can have a long suffix. On Neoverse V3,
            // `benchmarkShellExpandPath` took 31 ns with the vector search
            // in `mem.findScalarPos` and 28 ns with this loop (medians).
            for (s[1..], 1..) |byte, end| {
                if (byte == '}') return .{ .name = s[1..end], .consumed = end + 2 };
            }
            // No later `${` in this string can find a `}` either.
            unclosed.* = true;
        }
        return .{ .name = "", .consumed = 2 };
    }
    if (isShellSpecial(s[0])) return .{ .name = s[0..1], .consumed = 2 };
    var i: usize = 0;
    while (i < s.len and isVariableNameByte(s[i])) i += 1;
    return .{ .name = s[0..i], .consumed = i + 1 };
}

/// Why `write` stopped.
pub const Error = error{
    /// The caller's output buffer is full. `w` decides what "full" means.
    NoSpaceLeft,
};

/// Write `s` to `w`, substituting every reference.
///
/// `get(ctx, name)` returns the value for `name`, or null when the caller
/// does not know the name, and a null answer writes the reference exactly as
/// it was written. An unknown name therefore costs one lookup and changes
/// nothing, and a caller that treats an unset name as empty returns `""`
/// instead of null.
///
/// `w` is any type with `push(self: *Self, byte: u8) Error!void` and
/// `pushSlice(self: *Self, bytes: []const u8) Error!void`. Nothing is
/// allocated and nothing is buffered: the output is the caller's.
/// `w` and `get` must not change the unread bytes of `s`.
///
/// The scan takes linear time in `s.len`, apart from `get` and the writer.
/// If no `}` follows a `${`, `write` drops those two bytes and continues
/// the scan. `${}` writes nothing. A `$` that cannot start a reference stays
/// a `$`.
pub fn write(w: anytype, s: []const u8, ctx: anytype, get: anytype) Error!void {
    var unclosed = false;
    var i: usize = 0;
    var j: usize = 0;
    while (j < s.len) {
        if (s[j] != '$') {
            j += 1;
            continue;
        }
        const reference = scan(s[j + 1 ..], &unclosed) orelse {
            j += 1;
            continue;
        };
        try w.pushSlice(s[i..j]);
        if (reference.name.len == 0) {
            // A dollar the scan cannot name. It stays as written, unless a
            // brace was there for the scan to eat.
            if (reference.consumed == 1) try w.push('$');
        } else if (get(ctx, reference.name)) |value| {
            try w.pushSlice(value);
        } else {
            try w.pushSlice(s[j..][0..reference.consumed]);
        }
        j += reference.consumed;
        i = j;
    }
    try w.pushSlice(s[i..]);
}

/// The bytes that are a one-byte name on their own: Go's `isShellSpecialVar`.
fn isShellSpecial(byte: u8) bool {
    return switch (byte) {
        '*', '#', '$', '@', '!', '?', '-', '0'...'9' => true,
        else => false,
    };
}

/// A byte that continues an unbraced variable name: ASCII letters, digits,
/// and underscore. It is narrower than `shell.isNameByte`: a name in source
/// text also runs through a dot.
fn isVariableNameByte(byte: u8) bool {
    return byte == '_' or ascii.isAlphanumeric(byte);
}

/// One name and its value, for the tests.
const Variable = struct {
    name: []const u8,
    value: []const u8,
};

/// A lookup over a fixed table, in the shape `write` takes.
const Table = struct {
    variables: []const Variable,

    fn get(self: Table, name: []const u8) ?[]const u8 {
        for (self.variables) |variable| {
            if (mem.eql(u8, variable.name, name)) return variable.value;
        }
        return null;
    }
};

/// The writer `write` takes: a caller-owned buffer and the next free byte.
const Buffer = struct {
    bytes: []u8,
    written: usize,

    pub fn push(self: *Buffer, byte: u8) Error!void {
        if (self.written == self.bytes.len) return error.NoSpaceLeft;
        self.bytes[self.written] = byte;
        self.written += 1;
    }

    pub fn pushSlice(self: *Buffer, bytes: []const u8) Error!void {
        if (bytes.len > self.bytes.len - self.written) return error.NoSpaceLeft;
        @memcpy(self.bytes[self.written..][0..bytes.len], bytes);
        self.written += bytes.len;
    }
};

fn expectWrite(table: Table, source: []const u8, expected: []const u8) !void {
    var bytes: [128]u8 = undefined;
    var buffer: Buffer = .{ .bytes = &bytes, .written = 0 };
    try write(&buffer, source, table, Table.get);
    try testing.expectEqualStrings(expected, buffer.bytes[0..buffer.written]);
}

test next {
    const Reference = struct {
        after: []const u8,
        name: []const u8,
        consumed: usize,
    };
    const cases = [_]Reference{
        .{ .after = "FOO", .name = "FOO", .consumed = 4 },
        .{ .after = "FOO/bar", .name = "FOO", .consumed = 4 },
        .{ .after = "_A1", .name = "_A1", .consumed = 4 },
        .{ .after = "{FOO}", .name = "FOO", .consumed = 6 },
        .{ .after = "{A:-b}", .name = "A:-b", .consumed = 7 },
        .{ .after = "{_}", .name = "_", .consumed = 4 },
        .{ .after = "{0}", .name = "0", .consumed = 4 },
        .{ .after = "-", .name = "-", .consumed = 2 },
        .{ .after = "$", .name = "$", .consumed = 2 },
        .{ .after = "?", .name = "?", .consumed = 2 },
        .{ .after = "{}", .name = "", .consumed = 3 },
        .{ .after = "{", .name = "", .consumed = 2 },
        .{ .after = "{FOO", .name = "", .consumed = 2 },
        .{ .after = " ", .name = "", .consumed = 1 },
        .{ .after = ".", .name = "", .consumed = 1 },
    };
    for (cases) |case| {
        const reference = next(case.after) orelse return error.MissingReference;
        try testing.expectEqualStrings(case.name, reference.name);
        try testing.expectEqual(case.consumed, reference.consumed);
    }
    try testing.expect(next("") == null);
}

test write {
    const table: Table = .{ .variables = &.{
        .{ .name = "FOO", .value = "foo" },
        .{ .name = "EMPTY", .value = "" },
        .{ .name = "A:-b", .value = "braced" },
        .{ .name = "", .value = "unexpected lookup" },
    } };

    try expectWrite(table, "", "");
    try expectWrite(table, "no references", "no references");
    try expectWrite(table, "$FOO", "foo");
    try expectWrite(table, "a $FOO b ${FOO} c", "a foo b foo c");
    try expectWrite(table, "$FOO/bar", "foo/bar");
    try expectWrite(table, "$EMPTY", "");

    // The name reaches the lookup whole, so what a `:-` means is the caller's
    // rule and not the scan's.
    try expectWrite(table, "${A:-b}", "braced");

    // A null answer leaves the reference as written.
    try expectWrite(table, "$MISSING", "$MISSING");
    try expectWrite(table, "${MISSING}", "${MISSING}");
    try expectWrite(table, "$$", "$$");
    try expectWrite(table, "$?", "$?");

    // The first `}` ends the name, even if it contains another `${`.
    try expectWrite(table, "${${FOO}", "${${FOO}");

    // An unclosed `${` drops just those two bytes. The scan continues.
    try expectWrite(table, "x${}y", "xy");
    try expectWrite(table, "${MISSING", "MISSING");
    try expectWrite(table, "${$", "$");
    try expectWrite(table, "${}${FOO}${x${$FOO", "fooxfoo");
    try expectWrite(table, "${${$MISSING", "$MISSING");
    try expectWrite(table, "$ MISSING", "$ MISSING");
    try expectWrite(table, "trailing $", "trailing $");
}

test "write bounds the work for repeated unclosed references" {
    comptime {
        // A fresh search at each `${` visits 65,280 bytes in a 512-byte input.
        @setEvalBranchQuota(16_384);
        const pairs: [256][2]u8 = @splat("${".*);
        try expectWrite(.{ .variables = &.{} }, mem.asBytes(&pairs), "");
    }
}

test "write stops at the end of the caller's buffer" {
    const table: Table = .{ .variables = &.{
        .{ .name = "FOO", .value = "foo" },
    } };
    var bytes: [2]u8 = undefined;
    var buffer: Buffer = .{ .bytes = &bytes, .written = 0 };
    try testing.expectError(error.NoSpaceLeft, write(&buffer, "a$FOO", table, Table.get));
    try testing.expectEqualStrings("a", bytes[0..buffer.written]);
}

test {
    testing.refAllDecls(@This());
}
