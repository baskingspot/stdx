//! The logfmt module's benchmarks: parsing a plain line, parsing a line of
//! quoted and escaped values, and writing a line of entries.

const std = @import("std");
const Io = std.Io;

const stdx = @import("stdx");
const logfmt = stdx.logfmt;
const testingx = @import("testingx");

const plain_line = "level=info msg=\"connection accepted\" active path=/health count=2\n";
const quoted_line =
    "level=warn msg=\"auth denied for user \\\"a b\\\"\" " ++
    "user=\"\\u00e9lise\" detail=\"line1\\nline2\\tend\" active\n";

pub fn benchmarkLogfmtParse(b: *testingx.B) !void {
    b.setBytes(plain_line.len);
    const input = b.blackBox(plain_line);
    var entries: [16]logfmt.Entry = undefined;
    var scratch: [plain_line.len]u8 = undefined;
    var sink: usize = 0;
    defer b.keepAlive(sink);
    while (try b.loop()) {
        const doc = try logfmt.parse(input, &entries, &scratch, .{});
        sink +%= doc.entries.len;
    }
}

pub fn benchmarkLogfmtParseQuoted(b: *testingx.B) !void {
    b.setBytes(quoted_line.len);
    const input = b.blackBox(quoted_line);
    var entries: [16]logfmt.Entry = undefined;
    var scratch: [quoted_line.len]u8 = undefined;
    var sink: usize = 0;
    defer b.keepAlive(sink);
    while (try b.loop()) {
        const doc = try logfmt.parse(input, &entries, &scratch, .{});
        sink +%= doc.entries.len;
    }
}

pub fn benchmarkLogfmtWrite(b: *testingx.B) !void {
    const entries = [_]logfmt.Entry{
        .{ .key = "level", .value = "info" },
        .{ .key = "msg", .value = "connection accepted" },
        .{ .key = "active", .value = null },
        .{ .key = "path", .value = "/health" },
        .{ .key = "detail", .value = "line1\nline2\ttab" },
    };
    const input = b.blackBox(&entries);

    // The first write sizes the line for the bytes-per-operation report.
    var measure: [256]u8 = undefined;
    var first: Io.Writer = .fixed(&measure);
    try logfmt.write(&first, input);
    b.setBytes(@intCast(first.end));

    var buffer: [256]u8 = undefined;
    var sink: usize = 0;
    defer b.keepAlive(sink);
    while (try b.loop()) {
        var w: Io.Writer = .fixed(&buffer);
        try logfmt.write(&w, input);
        sink +%= w.end;
    }
}
