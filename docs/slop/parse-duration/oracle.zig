//! The Zig side of the `Duration.parse` differential oracle.
//!
//! Reads one case per line, writes `OK <nanoseconds>` or `ERR <name>` per
//! line. `compare.go` feeds it the same cases as Go's `time.ParseDuration`.
//! A dev tool only; not part of the package.

const std = @import("std");
const mem = std.mem;
const posix = std.posix;

const Duration = @import("duration");

var input: [64 << 20]u8 = undefined;

pub fn main() !void {
    var length: usize = 0;
    while (length < input.len) {
        const n = try posix.read(0, input[length..]);
        if (n == 0) break;
        length += n;
    }

    var out: [128]u8 = undefined;
    var start: usize = 0;
    while (start < length) {
        const end = mem.findScalarPos(u8, input[0..length], start, '\n') orelse length;
        const line = input[start..end];
        const text = if (line.len != 0 and line[line.len - 1] == '\r')
            line[0 .. line.len - 1]
        else
            line;
        const parsed = Duration.parse(text);
        const rendered = if (parsed) |duration|
            mem.print(&out, "OK {d}\n", .{duration.nanoseconds}) catch unreachable
        else |err|
            mem.print(&out, "ERR {s}\n", .{@errorName(err)}) catch unreachable;
        writeAll(rendered);
        start = end + 1;
    }
}

fn writeAll(bytes: []const u8) void {
    std.Io.File.stdout().writeStreamingAll(std.Options.debug_io, bytes) catch return;
}
