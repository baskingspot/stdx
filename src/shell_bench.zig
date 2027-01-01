//! Shell word quoting and parameter expansion.

const std = @import("std");
const Io = std.Io;
const mem = std.mem;
const Allocator = mem.Allocator;

const stdx = @import("stdx");
const shellx = stdx.shell;
const testingx = @import("testingx");

const bare = "ABC_0123-@,./";
const path = "/nix/store/9f0j4q2m7c3v1b8n6x5z-zig-0.17.1/bin:/usr/local/bin:/usr/bin:/bin";
const escaped = "a b'c\\d\n\te\x01\xc3\xa9";
const long: [4096]u8 = blk: {
    @setEvalBranchQuota(5000);
    var out: [4096]u8 = undefined;
    for (&out, 0..) |*byte, i| byte.* = "abc/"[i % 4];
    break :blk out;
};

pub fn benchmarkShellQuoteBashBare(b: *testingx.B) !void {
    b.setBytes(bare.len);
    var buffer: [64]u8 = undefined;
    var sink: usize = 0;
    defer b.keepAlive(sink);
    while (try b.loop()) {
        var w: Io.Writer = .fixed(&buffer);
        try shellx.quote(.bash, &w, b.blackBox(bare));
        sink +%= w.end;
    }
}

pub fn benchmarkShellQuoteBashPath(b: *testingx.B) !void {
    b.setBytes(path.len);
    var buffer: [512]u8 = undefined;
    var sink: usize = 0;
    defer b.keepAlive(sink);
    while (try b.loop()) {
        var w: Io.Writer = .fixed(&buffer);
        try shellx.quote(.bash, &w, b.blackBox(path));
        sink +%= w.end;
    }
}

pub fn benchmarkShellQuoteBashPathBytewise(b: *testingx.B) !void {
    b.setBytes(path.len);
    var buffer: [512]u8 = undefined;
    var sink: usize = 0;
    defer b.keepAlive(sink);
    while (try b.loop()) {
        var w: Io.Writer = .fixed(&buffer);
        try bytewiseBash(&w, b.blackBox(path));
        sink +%= w.end;
    }
}

pub fn benchmarkShellQuoteBashPathAlloc(b: *testingx.B) !void {
    b.setBytes(path.len);
    var sink: usize = 0;
    defer b.keepAlive(sink);
    while (try b.loop()) {
        const quoted = try allocBash(b.allocator, b.blackBox(path));
        sink +%= quoted.len;
        b.allocator.free(quoted);
    }
}

pub fn benchmarkShellQuoteBashEscaped(b: *testingx.B) !void {
    b.setBytes(escaped.len);
    var buffer: [128]u8 = undefined;
    var sink: usize = 0;
    defer b.keepAlive(sink);
    while (try b.loop()) {
        var w: Io.Writer = .fixed(&buffer);
        try shellx.quote(.bash, &w, b.blackBox(escaped));
        sink +%= w.end;
    }
}

pub fn benchmarkShellQuoteBashEscapedBytewise(b: *testingx.B) !void {
    b.setBytes(escaped.len);
    var buffer: [128]u8 = undefined;
    var sink: usize = 0;
    defer b.keepAlive(sink);
    while (try b.loop()) {
        var w: Io.Writer = .fixed(&buffer);
        try bytewiseBash(&w, b.blackBox(escaped));
        sink +%= w.end;
    }
}

pub fn benchmarkShellQuoteBashLong(b: *testingx.B) !void {
    b.setBytes(long.len);
    var buffer: [long.len + 8]u8 = undefined;
    var sink: usize = 0;
    defer b.keepAlive(sink);
    while (try b.loop()) {
        var w: Io.Writer = .fixed(&buffer);
        try shellx.quote(.bash, &w, b.blackBox(&long));
        sink +%= w.end;
    }
}

pub fn benchmarkShellQuoteBashLongBytewise(b: *testingx.B) !void {
    b.setBytes(long.len);
    var buffer: [long.len + 8]u8 = undefined;
    var sink: usize = 0;
    defer b.keepAlive(sink);
    while (try b.loop()) {
        var w: Io.Writer = .fixed(&buffer);
        try bytewiseBash(&w, b.blackBox(&long));
        sink +%= w.end;
    }
}

pub fn benchmarkShellQuotePosixPath(b: *testingx.B) !void {
    b.setBytes(path.len);
    var buffer: [512]u8 = undefined;
    var sink: usize = 0;
    defer b.keepAlive(sink);
    while (try b.loop()) {
        var w: Io.Writer = .fixed(&buffer);
        try shellx.quote(.posix, &w, b.blackBox(path));
        sink +%= w.end;
    }
}

pub fn benchmarkShellQuotePosixEscaped(b: *testingx.B) !void {
    b.setBytes(escaped.len);
    var buffer: [128]u8 = undefined;
    var sink: usize = 0;
    defer b.keepAlive(sink);
    while (try b.loop()) {
        var w: Io.Writer = .fixed(&buffer);
        try shellx.quote(.posix, &w, b.blackBox(escaped));
        sink +%= w.end;
    }
}

pub fn benchmarkShellQuoteFishPath(b: *testingx.B) !void {
    b.setBytes(path.len);
    var buffer: [512]u8 = undefined;
    var sink: usize = 0;
    defer b.keepAlive(sink);
    while (try b.loop()) {
        var w: Io.Writer = .fixed(&buffer);
        try shellx.quote(.fish, &w, b.blackBox(path));
        sink +%= w.end;
    }
}

pub fn benchmarkShellQuoteFishEscaped(b: *testingx.B) !void {
    b.setBytes(escaped.len);
    var buffer: [256]u8 = undefined;
    var sink: usize = 0;
    defer b.keepAlive(sink);
    while (try b.loop()) {
        var w: Io.Writer = .fixed(&buffer);
        try shellx.quote(.fish, &w, b.blackBox(escaped));
        sink +%= w.end;
    }
}

pub fn benchmarkShellExpandPath(b: *testingx.B) !void {
    try benchExpand(b, "${HOME}/bin:$HOME/.local/bin:$PATH");
}

// Each `${` consumes two bytes and writes none. Double the input to expose
// a search that revisits the rest of the string for each pair.
const pairs: [64 * 1024][2]u8 = @splat("${".*);
const unclosed = mem.asBytes(&pairs);

pub fn benchmarkShellExpandUnclosed32KiB(b: *testingx.B) !void {
    try benchExpand(b, unclosed[0 .. 32 * 1024]);
}

pub fn benchmarkShellExpandUnclosed64KiB(b: *testingx.B) !void {
    try benchExpand(b, unclosed[0 .. 64 * 1024]);
}

pub fn benchmarkShellExpandUnclosed128KiB(b: *testingx.B) !void {
    try benchExpand(b, unclosed);
}

fn benchExpand(b: *testingx.B, source: []const u8) !void {
    b.setBytes(@intCast(source.len));
    while (try b.loop()) {
        var writer: ExpandWriter = .{ .output = .empty };
        try shellx.expand.write(&writer, b.blackBox(source), {}, home);
        b.keepAlive(&writer);
    }
}

fn home(_: void, name: []const u8) ?[]const u8 {
    return if (mem.eql(u8, name, "HOME")) "/home/user" else null;
}

const ExpandWriter = struct {
    output: stdx.buffer.Array(u8, 64),

    pub fn push(self: *ExpandWriter, byte: u8) shellx.expand.Error!void {
        try self.output.append(byte);
    }

    pub fn pushSlice(self: *ExpandWriter, bytes: []const u8) shellx.expand.Error!void {
        try self.output.appendSlice(bytes);
    }
};

/// The direct port of direnv's `BashEscape`: one writer call per byte. The
/// reference point for the run copies in `quote`.
fn bytewiseBash(w: *Io.Writer, bytes: []const u8) Io.Writer.Error!void {
    if (bytes.len == 0) return w.writeAll("''");
    var wrapped = false;
    for (bytes) |byte| {
        if (bashClass(byte) != .bare) {
            wrapped = true;
            break;
        }
    }
    if (wrapped) try w.writeAll("$'");
    for (bytes) |byte| {
        const class = bashClass(byte);
        switch (class) {
            .bare, .plain => try w.writeByte(byte),
            .backslash => {
                try w.writeByte('\\');
                try w.writeByte(byte);
            },
            .named => try w.writeAll(switch (byte) {
                '\t' => "\\t",
                '\n' => "\\n",
                '\r' => "\\r",
                else => unreachable,
            }),
            .hex => {
                const digits = "0123456789abcdef";
                try w.writeAll(&[4]u8{ '\\', 'x', digits[byte >> 4], digits[byte & 0x0f] });
            },
        }
    }
    if (wrapped) try w.writeByte('\'');
}

/// The zirenv path before this module: count the exact escaped length, then
/// allocate once and fill.
fn allocBash(allocator: Allocator, bytes: []const u8) Allocator.Error![]u8 {
    if (bytes.len == 0) return allocator.dupe(u8, "''");
    var wrapped = false;
    var size: usize = 0;
    for (bytes) |byte| {
        switch (bashClass(byte)) {
            .bare => size += 1,
            .plain => {
                wrapped = true;
                size += 1;
            },
            .backslash => {
                wrapped = true;
                size += 2;
            },
            .named => {
                wrapped = true;
                size += 2;
            },
            .hex => {
                wrapped = true;
                size += 4;
            },
        }
    }
    if (wrapped) size += 3;
    const out = try allocator.alloc(u8, size);
    var w: Io.Writer = .fixed(out);
    bytewiseBash(&w, bytes) catch unreachable;
    return out;
}

const BashClass = enum { bare, plain, backslash, named, hex };

fn bashClass(byte: u8) BashClass {
    return switch (byte) {
        0x06 => .hex,
        0x09, 0x0a, 0x0d => .named,
        0x00...0x05, 0x07, 0x08, 0x0b, 0x0c, 0x0e...0x1f => .hex,
        0x20...0x26 => .plain,
        '\'' => .backslash,
        0x28...0x2b => .plain,
        ','...'/', '0'...'9' => .bare,
        ':'...'?' => .plain,
        '@', 'A'...'Z' => .bare,
        '[', ']', '^', '`', 'a'...'z', '{'...'~' => .plain,
        '\\' => .backslash,
        '_' => .bare,
        0x7f...0xff => .hex,
    };
}
