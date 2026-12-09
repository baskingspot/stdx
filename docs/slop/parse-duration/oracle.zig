//! The Zig side of the `Duration.parse` differential oracle.
//!
//! Reads one case per line, writes `OK <nanoseconds>` or `ERR <name>` per
//! line. `compare.go` feeds it the same cases as Go's `time.ParseDuration`.
//! A dev tool only; not part of the package.

const std = @import("std");
const builtin = @import("builtin");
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
        const end = std.mem.indexOfScalarPos(u8, input[0..length], start, '\n') orelse length;
        const line = input[start..end];
        const text = if (line.len != 0 and line[line.len - 1] == '\r') line[0 .. line.len - 1] else line;
        const parsed = Duration.parse(text);
        const rendered = if (parsed) |duration|
            std.fmt.bufPrint(&out, "OK {d}\n", .{duration.nanoseconds}) catch unreachable
        else |err|
            std.fmt.bufPrint(&out, "ERR {s}\n", .{@errorName(err)}) catch unreachable;
        writeAll(rendered);
        start = end + 1;
    }
}

fn writeAll(bytes: []const u8) void {
    var written: usize = 0;
    while (written < bytes.len) {
        const rest = bytes[written..];
        const n: usize = switch (builtin.os.tag) {
            .linux => std.os.linux.write(1, rest.ptr, rest.len),
            else => blk: {
                const rc = std.c.write(1, rest.ptr, rest.len);
                if (rc < 0) return;
                break :blk @intCast(rc);
            },
        };
        if (n == 0) return;
        written += n;
    }
}
