//! The json module's benchmarks: single-pass JSON string encoding against
//! `std.json.Stringify.encodeJsonString` across plain ASCII, escaped ASCII,
//! and valid UTF-8 inputs.

const std = @import("std");
const Io = std.Io;
const testingx = @import("testingx");

const stdx = @import("stdx");
const jsonx = stdx.json;

const plain_short = "TLS_AES_128_GCM_SHA256";
const plain_long =
    "connection accepted from upstream pool member on primary listener " ++
    "after mutual TLS handshake completed with session resumption enabled";
const escaped_mixed = "user\"name\\with\ncontrols\x01\x02and\ttabs_0123456789_abcdef";
const utf8_text = "héllo 世界 — café résumé naïve 日本語テスト 🚀🎉";

pub fn benchmarkJsonWriteStringPlainShort(b: *testingx.B) !void {
    var buf: [256]u8 = undefined;
    var sink: usize = 0;
    defer b.keepAlive(sink);
    while (try b.loop()) {
        var w: Io.Writer = .fixed(&buf);
        try jsonx.writeString(&w, b.blackBox(plain_short));
        sink +%= w.end;
    }
}

pub fn benchmarkJsonStdWriteStringPlainShort(b: *testingx.B) !void {
    var buf: [256]u8 = undefined;
    var sink: usize = 0;
    defer b.keepAlive(sink);
    while (try b.loop()) {
        var w: Io.Writer = .fixed(&buf);
        var jw: std.json.Stringify = .{ .writer = &w, .options = .{} };
        try jw.write(b.blackBox(plain_short));
        sink +%= w.end;
    }
}

pub fn benchmarkJsonWriteStringPlainLong(b: *testingx.B) !void {
    var buf: [512]u8 = undefined;
    var sink: usize = 0;
    defer b.keepAlive(sink);
    while (try b.loop()) {
        var w: Io.Writer = .fixed(&buf);
        try jsonx.writeString(&w, b.blackBox(plain_long));
        sink +%= w.end;
    }
}

pub fn benchmarkJsonStdWriteStringPlainLong(b: *testingx.B) !void {
    var buf: [512]u8 = undefined;
    var sink: usize = 0;
    defer b.keepAlive(sink);
    while (try b.loop()) {
        var w: Io.Writer = .fixed(&buf);
        var jw: std.json.Stringify = .{ .writer = &w, .options = .{} };
        try jw.write(b.blackBox(plain_long));
        sink +%= w.end;
    }
}

pub fn benchmarkJsonWriteStringEscaped(b: *testingx.B) !void {
    var buf: [256]u8 = undefined;
    var sink: usize = 0;
    defer b.keepAlive(sink);
    while (try b.loop()) {
        var w: Io.Writer = .fixed(&buf);
        try jsonx.writeString(&w, b.blackBox(escaped_mixed));
        sink +%= w.end;
    }
}

pub fn benchmarkJsonStdWriteStringEscaped(b: *testingx.B) !void {
    var buf: [256]u8 = undefined;
    var sink: usize = 0;
    defer b.keepAlive(sink);
    while (try b.loop()) {
        var w: Io.Writer = .fixed(&buf);
        var jw: std.json.Stringify = .{ .writer = &w, .options = .{} };
        try jw.write(b.blackBox(escaped_mixed));
        sink +%= w.end;
    }
}

pub fn benchmarkJsonWriteStringUtf8(b: *testingx.B) !void {
    var buf: [256]u8 = undefined;
    var sink: usize = 0;
    defer b.keepAlive(sink);
    while (try b.loop()) {
        var w: Io.Writer = .fixed(&buf);
        try jsonx.writeString(&w, b.blackBox(utf8_text));
        sink +%= w.end;
    }
}

pub fn benchmarkJsonStdWriteStringUtf8(b: *testingx.B) !void {
    var buf: [256]u8 = undefined;
    var sink: usize = 0;
    defer b.keepAlive(sink);
    while (try b.loop()) {
        var w: Io.Writer = .fixed(&buf);
        var jw: std.json.Stringify = .{ .writer = &w, .options = .{} };
        try jw.write(b.blackBox(utf8_text));
        sink +%= w.end;
    }
}
