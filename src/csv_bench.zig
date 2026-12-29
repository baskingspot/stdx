//! The csv module's benchmarks: parsing plain and quoted records, streaming
//! through `Reader`, and writing one record through `writeRecord`.

const std = @import("std");
const Io = std.Io;

const stdx = @import("stdx");
const csv = stdx.csv;
const testingx = @import("testingx");

const plain =
    "id,name,city,score\r\n" ++
    "1,ada,london,93\r\n" ++
    "2,grace,new york,97\r\n" ++
    "3,linus,helsinki,88\r\n" ++
    "4,margaret,cambridge,95\r\n" ++
    "5,edsger,broningen,91\r\n" ++
    "6,barbara,pittsburgh,90\r\n" ++
    "7,alan,london,96\r\n" ++
    "8,donald,stanford,92\r\n";

const quoted =
    "id,name,note,amount\r\n" ++
    "1,\"Smith, Ada\",\"says \"\"hi\"\"\",12.50\r\n" ++
    "2,\"Lovelace, Ada\",\"line one\nline two\",99.00\r\n" ++
    "3,\"Hopper, Grace\",\"plain text\",45.00\r\n" ++
    "4,\"Hamilton, Margaret\",\"quoted \"\"word\"\" here\",72.00\r\n";

const write_fields = [_][]const u8{
    "1",
    "Ada, Lovelace",
    "says \"hi\"",
    "line\nbreak",
    "",
};

const write_payload: i64 = blk: {
    var total: usize = 0;
    for (write_fields) |field| total += field.len;
    break :blk total;
};

pub fn benchmarkCsvParse(b: *testingx.B) !void {
    b.setBytes(plain.len);
    var fields: [64]csv.Field = undefined;
    var records: [16]csv.Record = undefined;
    var scratch: [plain.len]u8 = undefined;
    var sink: usize = 0;
    defer b.keepAlive(sink);
    while (try b.loop()) {
        const doc = try csv.parse(b.blackBox(plain), &fields, &records, &scratch, .{});
        sink +%= doc.records.len;
    }
}

pub fn benchmarkCsvParseQuoted(b: *testingx.B) !void {
    b.setBytes(quoted.len);
    var fields: [32]csv.Field = undefined;
    var records: [8]csv.Record = undefined;
    var scratch: [quoted.len]u8 = undefined;
    var sink: usize = 0;
    defer b.keepAlive(sink);
    while (try b.loop()) {
        const doc = try csv.parse(b.blackBox(quoted), &fields, &records, &scratch, .{});
        sink +%= doc.records.len;
    }
}

pub fn benchmarkCsvReader(b: *testingx.B) !void {
    b.setBytes(plain.len);
    var fields: [4]csv.Field = undefined;
    var scratch: [64]u8 = undefined;
    var sink: usize = 0;
    defer b.keepAlive(sink);
    while (try b.loop()) {
        var reader: csv.Reader = .init(b.blackBox(plain), &fields, &scratch, .{});
        while (try reader.next()) |record| sink +%= record.len;
    }
}

pub fn benchmarkCsvWrite(b: *testingx.B) !void {
    b.setBytes(write_payload);
    var buffer: [256]u8 = undefined;
    var sink: usize = 0;
    defer b.keepAlive(sink);
    while (try b.loop()) {
        var w: Io.Writer = .fixed(&buffer);
        try csv.writeRecord(&w, b.blackBox(&write_fields), .{});
        sink +%= w.end;
    }
}
