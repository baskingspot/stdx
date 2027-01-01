const std = @import("std");
const testing = std.testing;

const csv = @import("stdx").csv;

// A file with a quoted field, a comma inside quotes, and a CRLF terminator.
test "parse a CSV file" {
    const source = "name,note\r\n\"Smith, Ada\",\"likes \"\"quotes\"\"\"\r\n";

    // The field array holds every field in file order, one slice per record.
    // The scratch buffer holds decoded fields and is never larger than needed.
    var fields: [8]csv.Field = undefined;
    var records: [4]csv.Record = undefined;
    var scratch: [source.len]u8 = undefined;

    // A failed parse fills the diagnostics struct. A successful parse leaves
    // it untouched.
    var diagnostics: csv.Diagnostics = undefined;
    const doc = csv.parse(source, &fields, &records, &scratch, .{
        .diagnostics = &diagnostics,
    }) catch {
        std.debug.print("{s} at line {d}, column {d}\n", .{
            diagnostics.message(),
            diagnostics.line,
            diagnostics.column,
        });
        return error.BadCsv;
    };

    try testing.expectEqual(@as(usize, 2), doc.records.len);
    try testing.expectEqualStrings("name", doc.records[0].fields[0].bytes);
    try testing.expectEqualStrings("note", doc.records[0].fields[1].bytes);
    try testing.expectEqualStrings("Smith, Ada", doc.records[1].fields[0].bytes);
    try testing.expectEqualStrings("likes \"quotes\"", doc.records[1].fields[1].bytes);
    try testing.expectEqual(csv.Quote.quoted, doc.records[1].fields[1].quote);
}
