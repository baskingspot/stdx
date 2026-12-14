//! The Zig side of the `shell` conformance oracle.
//!
//! Writes the corpus the shells evaluate, and one script per dialect and
//! position. A script prints every quoted word through `printf '%s\0'`, so the
//! output is the words the shell read back, separated by NUL. `run.sh` runs
//! each script in its shells and compares the stream with `expected.bin`.
//!
//! A dev tool only; not part of the package.

const std = @import("std");
const Io = std.Io;

const shell = @import("shell");

/// Cases longer than this are not generated.
const max_case = 64;

pub fn main(init: std.process.Init) !void {
    const arena = init.arena.allocator();
    const io = init.io;
    const raw_args = try init.minimal.args.toSlice(arena);
    const work = if (raw_args.len > 1) raw_args[1] else return error.MissingWorkDirectory;

    var cases: std.ArrayList([]const u8) = .empty;
    try addCurated(arena, &cases);
    try addSingleBytes(arena, &cases);
    try addNeighbors(arena, &cases);
    try addSpecialPairs(arena, &cases);
    try addGenerated(arena, &cases, 2000);

    try writeExpected(arena, io, work, cases.items);
    inline for ([_]shell.Dialect{ .posix, .bash, .fish }) |dialect| {
        try writeScript(arena, io, work, dialect, cases.items);
    }
    std.debug.print("shell-quote: {d} cases\n", .{cases.items.len});
}

const names = [_][]const u8{ "FOO", "foo", "A_B9" };

const curated = [_][]const u8{
    "",
    "-",
    "--",
    "abc",
    "ABC",
    "abc-def_ghi",
    "a b",
    " a",
    "a ",
    "  ",
    "it's",
    "'",
    "''",
    "\\",
    "\\\\",
    "c:\\path\\to",
    "a\nb",
    "a\r\nb",
    "a\tb",
    "one two three",
    "$HOME",
    "${HOME:-fallback}",
    "$(id)",
    "`id`",
    "a;b",
    "a&b",
    "a|b",
    "a>b",
    "a<b",
    "a*b",
    "a?b",
    "a[b]",
    "a{b}",
    "~",
    "user@host",
    "/nix/store/9f0j4q2m7c3v1b8n6x5z-zig-0.17.1/bin:/usr/local/bin:/usr/bin",
    "/usr/bin/env",
    "FOO=bar",
    "-n",
    "%s",
    "!",
    "#",
    "${x}",
    "\x01",
    "\x06",
    "\x1b",
    "\x7f",
    "\xc3\xa9",
    "héllo 世界",
    "🚀",
};

fn addCurated(arena: std.mem.Allocator, cases: *std.ArrayList([]const u8)) !void {
    for (curated) |text| try cases.append(arena, text);
}

fn addSingleBytes(arena: std.mem.Allocator, cases: *std.ArrayList([]const u8)) !void {
    for (1..256) |byte| {
        const text = try arena.alloc(u8, 1);
        text[0] = @intCast(byte);
        try cases.append(arena, text);
    }
}

/// Every byte next to a plain byte, on both sides and doubled, so the class
/// boundaries around the word are exercised in more than one position.
fn addNeighbors(arena: std.mem.Allocator, cases: *std.ArrayList([]const u8)) !void {
    for (1..256) |byte| {
        const b: u8 = @intCast(byte);
        const before = try arena.alloc(u8, 2);
        before[0] = b;
        before[1] = 'A';
        try cases.append(arena, before);

        const after = try arena.alloc(u8, 2);
        after[0] = 'A';
        after[1] = b;
        try cases.append(arena, after);

        const doubled = try arena.alloc(u8, 2);
        doubled[0] = b;
        doubled[1] = b;
        try cases.append(arena, doubled);
    }
}

const special = [_]u8{ ' ', '\'', '\\', '$', '`', '!', '\n', '\t', '\r', 27, 127, 128, 255, 'a', 'Z', '-', ':', '/' };

fn addSpecialPairs(arena: std.mem.Allocator, cases: *std.ArrayList([]const u8)) !void {
    for (special) |left| {
        for (special) |right| {
            const pair = try arena.alloc(u8, 2);
            pair[0] = left;
            pair[1] = right;
            try cases.append(arena, pair);
        }
    }
}

var state: u64 = 0x243f6a8885a308d3;

fn nextByte() u8 {
    state ^= state << 13;
    state ^= state >> 7;
    state ^= state << 17;
    return @truncate(1 + (state >> 32) % 255);
}

fn addGenerated(arena: std.mem.Allocator, cases: *std.ArrayList([]const u8), count: usize) !void {
    for (0..count) |_| {
        const length = nextByte() % (max_case + 1);
        const text = try arena.alloc(u8, length);
        for (text) |*byte| byte.* = nextByte();
        try cases.append(arena, text);
    }
}

fn writeExpected(
    arena: std.mem.Allocator,
    io: Io,
    work: []const u8,
    cases: []const []const u8,
) !void {
    var out: std.ArrayList(u8) = .empty;
    var hex: std.ArrayList(u8) = .empty;
    const digits = "0123456789abcdef";
    for (cases) |text| {
        try out.appendSlice(arena, text);
        try out.append(arena, 0);
        for (text) |byte| {
            try hex.append(arena, digits[byte >> 4]);
            try hex.append(arena, digits[byte & 0x0f]);
        }
        try hex.append(arena, '\n');
    }
    try writeFile(arena, io, work, "expected.bin", out.items);
    try writeFile(arena, io, work, "cases.hex", hex.items);
}

fn writeScript(
    arena: std.mem.Allocator,
    io: Io,
    work: []const u8,
    dialect: shell.Dialect,
    cases: []const []const u8,
) !void {
    var value_buffer: [max_case * 6 + 8]u8 = undefined;
    var name_buffer: [64]u8 = undefined;

    var argv: std.ArrayList(u8) = .empty;
    var vars: std.ArrayList(u8) = .empty;
    var exports: std.ArrayList(u8) = .empty;
    for (cases, 0..) |text, index| {
        var w: Io.Writer = .fixed(&value_buffer);
        try shell.quote(dialect, &w, text);
        const quoted = w.buffered();

        try argv.appendSlice(arena, "printf '%s\\0' ");
        try argv.appendSlice(arena, quoted);
        try argv.append(arena, '\n');

        switch (dialect) {
            .fish => try vars.appendSlice(arena, "set -l X "),
            else => try vars.appendSlice(arena, "X="),
        }
        try vars.appendSlice(arena, quoted);
        try vars.appendSlice(arena, "; printf '%s\\0' \"$X\"\n");

        // The zirenv shape: both the name and the value are quoted.
        const name = names[index % names.len];
        var nw: Io.Writer = .fixed(&name_buffer);
        try shell.quote(dialect, &nw, name);
        switch (dialect) {
            .fish => try exports.appendSlice(arena, "set -x -g "),
            else => try exports.appendSlice(arena, "export "),
        }
        try exports.appendSlice(arena, nw.buffered());
        try exports.append(arena, if (dialect == .fish) ' ' else '=');
        try exports.appendSlice(arena, quoted);
        try exports.appendSlice(arena, "; printf '%s\\0' \"$");
        try exports.appendSlice(arena, name);
        try exports.appendSlice(arena, "\"\n");
    }

    const tag = @tagName(dialect);
    try writeScriptFile(arena, io, work, tag, "argv", argv.items);
    try writeScriptFile(arena, io, work, tag, "var", vars.items);
    try writeScriptFile(arena, io, work, tag, "export", exports.items);
}

fn writeScriptFile(
    arena: std.mem.Allocator,
    io: Io,
    work: []const u8,
    tag: []const u8,
    mode: []const u8,
    bytes: []const u8,
) !void {
    var buffer: [64]u8 = undefined;
    const name = try std.fmt.bufPrint(&buffer, "{s}.{s}.sh", .{ tag, mode });
    try writeFile(arena, io, work, name, bytes);
}

fn writeFile(
    arena: std.mem.Allocator,
    io: Io,
    work: []const u8,
    name: []const u8,
    bytes: []const u8,
) !void {
    const path = try std.fmt.allocPrint(arena, "{s}/{s}", .{ work, name });
    const file = try Io.Dir.cwd().createFile(io, path, .{});
    defer file.close(io);
    try file.writeStreamingAll(io, bytes);
}
