const std = @import("std");
const Io = std.Io;

const logfmt = @import("stdx").logfmt;

// Write entries as one line, then parse that line again. The writer quotes a
// value that holds a space, a control byte, `=`, `"`, or 0x7f.
test "write a logfmt line" {
    const entries = [_]logfmt.Entry{
        .{ .key = "level", .value = "info" },
        .{ .key = "msg", .value = "a value with spaces" },
        .{ .key = "active", .value = null },
        .{ .key = "empty", .value = "" },
    };

    var buffer: [128]u8 = undefined;
    var w: Io.Writer = .fixed(&buffer);
    try logfmt.write(&w, &entries);
    try std.testing.expectEqualStrings(
        "level=info msg=\"a value with spaces\" active empty=",
        w.buffered(),
    );

    var parsed: [8]logfmt.Entry = undefined;
    var scratch: [buffer.len]u8 = undefined;
    const doc = try logfmt.parse(w.buffered(), &parsed, &scratch, .{});
    try std.testing.expectEqualStrings("a value with spaces", doc.get("msg").?.value.?);
    try std.testing.expect(doc.get("active").?.value == null);
    try std.testing.expectEqualStrings("", doc.get("empty").?.value.?);
}

test "write one entry" {
    var buffer: [64]u8 = undefined;
    var w: Io.Writer = .fixed(&buffer);
    try logfmt.writeEntry(&w, .{ .key = "msg", .value = "line one\nline two" });
    try std.testing.expectEqualStrings("msg=\"line one\\nline two\"", w.buffered());
}
