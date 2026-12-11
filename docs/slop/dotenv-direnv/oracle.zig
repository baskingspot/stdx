//! The Zig side of the `dotenv` differential oracle.
//!
//! Reads one `<hex env>:<hex source>` case per line. The environment is a
//! newline-separated `NAME=VALUE` list, so both parsers see the same names.
//! Writes `K <hex key> <hex value>` per entry, `E <name>` on failure, and `--`
//! after every case. `compare.go` supplies the cases and compares the output
//! with direnv's `pkg/dotenv`.
//!
//! A dev tool only; not part of the package.

const std = @import("std");
const builtin = @import("builtin");
const posix = std.posix;
const mem = std.mem;

const dotenv = @import("dotenv");

const max_case = 16384;
const max_env = 4096;

var input: [8 << 20]u8 = undefined;
var env_bytes: [max_env]u8 = undefined;
var case_bytes: [max_case]u8 = undefined;
var scratch: [max_case * 2]u8 = undefined;
var expanded: [1 << 20]u8 = undefined;

const Variable = struct {
    name: []const u8,
    value: []const u8,
};

const Environment = struct {
    variables: []const Variable,

    pub fn get(self: Environment, name: []const u8) ?[]const u8 {
        for (self.variables) |variable| {
            if (mem.eql(u8, variable.name, name)) return variable.value;
        }
        return null;
    }
};

pub fn main() !void {
    var length: usize = 0;
    while (length < input.len) {
        const n = try posix.read(0, input[length..]);
        if (n == 0) break;
        length += n;
    }

    var start: usize = 0;
    while (start < length) {
        const end = mem.findScalarPos(u8, input[0..length], start, '\n') orelse length;
        try runCase(input[start..end]);
        start = end + 1;
    }
}

fn runCase(line: []const u8) !void {
    const colon = mem.findScalar(u8, line, ':') orelse {
        writeError("Malformed");
        return;
    };
    const env_len = hexDecode(&env_bytes, line[0..colon]) catch {
        writeError("Malformed");
        return;
    };
    const case_len = hexDecode(&case_bytes, line[colon + 1 ..]) catch {
        writeError("Malformed");
        return;
    };

    var variables: [32]Variable = undefined;
    var count: usize = 0;
    var env_lines = mem.splitScalar(u8, env_bytes[0..env_len], '\n');
    while (env_lines.next()) |env_line| {
        if (env_line.len == 0) continue;
        const equals = mem.findScalar(u8, env_line, '=') orelse continue;
        if (count == variables.len) {
            writeError("TooManyEnv");
            return;
        }
        variables[count] = .{
            .name = env_line[0..equals],
            .value = env_line[equals + 1 ..],
        };
        count += 1;
    }

    var entries: [512]dotenv.Entry = undefined;
    var diagnostics: dotenv.Diagnostics = undefined;
    var doc = dotenv.parse(case_bytes[0..case_len], &entries, &scratch, .{
        .dialect = .ruby,
        .diagnostics = &diagnostics,
    }) catch |problem| {
        writeError(@errorName(problem));
        return;
    };
    dotenv.expand(&doc, &expanded, Environment{ .variables = variables[0..count] }) catch |problem| {
        writeError(@errorName(problem));
        return;
    };

    for (doc.entries) |entry| {
        var out: [max_case * 4 + 8]u8 = undefined;
        var n: usize = 0;
        out[n] = 'K';
        out[n + 1] = ' ';
        n += 2;
        n += hexEncode(out[n..], entry.key);
        out[n] = ' ';
        n += 1;
        n += hexEncode(out[n..], entry.value);
        out[n] = '\n';
        n += 1;
        writeAll(out[0..n]);
    }
    writeAll("--\n");
}

fn writeError(name: []const u8) void {
    var out: [128]u8 = undefined;
    const rendered = std.fmt.bufPrint(&out, "E {s}\n--\n", .{name}) catch unreachable;
    writeAll(rendered);
}

fn hexEncode(out: []u8, bytes: []const u8) usize {
    const digits = "0123456789abcdef";
    for (bytes, 0..) |byte, i| {
        out[i * 2] = digits[byte >> 4];
        out[i * 2 + 1] = digits[byte & 0x0f];
    }
    return bytes.len * 2;
}

fn hexDecode(out: []u8, hex: []const u8) !usize {
    if (hex.len % 2 != 0 or hex.len / 2 > out.len) return error.BadHex;
    var i: usize = 0;
    while (i < hex.len) : (i += 2) {
        const high = hexValue(hex[i]) orelse return error.BadHex;
        const low = hexValue(hex[i + 1]) orelse return error.BadHex;
        out[i / 2] = (high << 4) | low;
    }
    return hex.len / 2;
}

fn hexValue(byte: u8) ?u8 {
    return switch (byte) {
        '0'...'9' => byte - '0',
        'a'...'f' => byte - 'a' + 10,
        'A'...'F' => byte - 'A' + 10,
        else => null,
    };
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
