const std = @import("std");
const Io = std.Io;

const csv = @import("stdx").csv;

// Write records, then parse them back. A quoted field with a comma, a quote,
// and a line break survives the round trip unchanged.
test "write and read CSV records" {
    const rows: []const []const []const u8 = &.{
        &.{ "id", "note" },
        &.{ "1", "says \"hi\", then\nleaves" },
        &.{ "2", "" },
    };

    var buffer: [128]u8 = undefined;
    var w: Io.Writer = .fixed(&buffer);
    for (rows) |row| try csv.writeRecord(&w, row, .{});
    try std.testing.expectEqualStrings(
        "id,note\r\n1,\"says \"\"hi\"\", then\nleaves\"\r\n2,\"\"\r\n",
        w.buffered(),
    );

    var fields: [16]csv.Field = undefined;
    var records: [8]csv.Record = undefined;
    var scratch: [128]u8 = undefined;
    const doc = try csv.parse(w.buffered(), &fields, &records, &scratch, .{});

    try std.testing.expectEqual(rows.len, doc.records.len);
    for (rows, doc.records) |row, record| {
        try std.testing.expectEqual(row.len, record.fields.len);
        for (row, record.fields) |want, field| {
            try std.testing.expectEqualStrings(want, field.bytes);
        }
    }
}
