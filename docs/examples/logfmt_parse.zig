const std = @import("std");
const testing = std.testing;

const logfmt = @import("stdx").logfmt;

// A log line holds pairs of keys and values. A bare key has no value, and a
// quoted value holds spaces or escapes.
test "parse a logfmt line" {
    const source =
        \\level=info msg="connection accepted" active
        \\paths="/health /ready" count=2
        \\
    ;

    // The entries are the caller's array, and decoded quoted values need a
    // scratch buffer. `source.len` always fits, because decoding never
    // produces more bytes than the quoted text held.
    var entries: [8]logfmt.Entry = undefined;
    var scratch: [source.len]u8 = undefined;

    // A failed parse writes the byte that stopped it, and the line and column
    // of that byte, into the caller's struct. A successful parse leaves the
    // struct alone.
    var diagnostics: logfmt.Diagnostics = undefined;
    const doc = logfmt.parse(source, &entries, &scratch, .{
        .diagnostics = &diagnostics,
    }) catch {
        std.debug.print("{s} at line {d}, column {d}\n", .{
            diagnostics.message(),
            diagnostics.line,
            diagnostics.column,
        });
        return error.BadLogLine;
    };

    // `get` returns the last entry for a key. A bare key is present with a
    // null value, and an absent key returns null.
    try testing.expectEqualStrings("info", doc.get("level").?.value.?);
    try testing.expectEqualStrings("connection accepted", doc.get("msg").?.value.?);
    try testing.expectEqualStrings("/health /ready", doc.get("paths").?.value.?);
    try testing.expect(doc.get("active").?.value == null);
    try testing.expect(doc.get("missing") == null);

    // Every entry is a slice of the source or of the scratch buffer.
    try testing.expectEqual(@as(usize, 5), doc.entries.len);
}

// A line that does not fit the grammar reports the byte that stopped it.
test "report the byte that does not fit" {
    const source = "level=info msg=\"open\n";

    var entries: [4]logfmt.Entry = undefined;
    var scratch: [source.len]u8 = undefined;
    var diagnostics: logfmt.Diagnostics = undefined;

    try testing.expectError(
        logfmt.Error.UnterminatedQuote,
        logfmt.parse(source, &entries, &scratch, .{ .diagnostics = &diagnostics }),
    );

    // The offset points into the original bytes, and the line and column
    // count them.
    try testing.expectEqual(@as(u8, '"'), source[diagnostics.offset]);
    try testing.expectEqual(@as(u32, 1), diagnostics.line);
    try testing.expectEqual(@as(u32, 16), diagnostics.column);

    // `lineText` returns the offending line, and `message` names the problem.
    try testing.expectEqualStrings(
        "level=info msg=\"open",
        logfmt.lineText(source, diagnostics.line),
    );
    try testing.expectEqualStrings("unterminated quote", diagnostics.message());
}
