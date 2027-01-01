const std = @import("std");
const testing = std.testing;

const csv = @import("stdx").csv;

// The reader hands back one record at a time into the same field buffer. The
// scratch buffer is rewound for each record.
test "read records one at a time" {
    const source = "a,b\n\"c\nd\",e\n";
    var fields: [2]csv.Field = undefined;
    var scratch: [source.len]u8 = undefined;
    var reader: csv.Reader = .init(source, &fields, &scratch, .{});

    var count: usize = 0;
    while (try reader.next()) |record| {
        count += 1;
        // The slices are valid until the next call to `next`.
        try testing.expectEqual(@as(usize, 2), record.len);
        if (count == 1) {
            try testing.expectEqualStrings("a", record[0].bytes);
            try testing.expectEqualStrings("b", record[1].bytes);
        } else {
            try testing.expectEqualStrings("c\nd", record[0].bytes);
            try testing.expectEqualStrings("e", record[1].bytes);
        }
    }
    try testing.expectEqual(@as(usize, 2), count);
}
