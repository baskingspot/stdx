//! The memchr module's benchmarks: each scan over 50, 1024, and 102400
//! bytes, with a match near the end for forward scans or near the start for
//! reverse scans, and a miss that reaches the end. The std rows compare
//! against `std.mem.findScalar`, `findAny`, `findScalarLast`, `findLastAny`,
//! and `countScalar`. The mem rows compare forward two- and three-byte scans
//! against `stdx.mem.findAny`, and a reverse single-byte scan against
//! `stdx.mem.findScalarLast`.

const std = @import("std");
const fmt = std.fmt;

const stdx = @import("stdx");
const memx = stdx.mem;
const memchr = stdx.memchr;
const testingx = @import("testingx");

const max_len = 102400;
const sizes = [_]usize{ 50, 1024, 102400 };

const needles2 = [_]u8{ 0, 1 };
const needles3 = [_]u8{ 0, 1, 2 };

var forward_hit: [sizes.len][max_len]u8 = undefined;
var reverse_hit: [sizes.len][max_len]u8 = undefined;
var miss: [sizes.len][max_len]u8 = undefined;
var filled = false;

fn fill() void {
    if (filled) return;
    for (0..sizes.len) |s| {
        const len = sizes[s];
        for (0..len) |i| {
            const byte: u8 = @truncate(3 + i % 253);
            forward_hit[s][i] = byte;
            reverse_hit[s][i] = byte;
            miss[s][i] = byte;
        }
        @memcpy(forward_hit[s][len - 3 .. len], &needles3);
        @memcpy(reverse_hit[s][0..3], &needles3);
    }
    filled = true;
}

const Op = enum { find, find2, find3, rfind, rfind2, rfind3, count };
const Impl = enum { ours, std, mem };

fn select(comptime op: Op, comptime size_index: usize, comptime hit: bool) []const u8 {
    const len = sizes[size_index];
    const reverse = switch (op) {
        .rfind, .rfind2, .rfind3 => true,
        else => false,
    };
    if (!hit) return miss[size_index][0..len];
    return if (reverse) reverse_hit[size_index][0..len] else forward_hit[size_index][0..len];
}

fn run(
    comptime op: Op,
    comptime impl: Impl,
    comptime size_index: usize,
    comptime hit: bool,
    b: *testingx.B,
) !void {
    fill();
    const bytes = select(op, size_index, hit);
    b.setBytes(@intCast(bytes.len));
    var sink: usize = 0;
    defer b.keepAlive(sink);
    while (try b.loop()) {
        const hidden = b.blackBox(bytes);
        sink +%= switch (op) {
            .find => switch (impl) {
                .ours => memchr.find(hidden, 0) orelse 0,
                .std => std.mem.findScalar(u8, hidden, 0) orelse 0,
                .mem => unreachable,
            },
            .find2 => switch (impl) {
                .ours => memchr.find2(hidden, 0, 1) orelse 0,
                .std => std.mem.findAny(u8, hidden, &needles2) orelse 0,
                .mem => memx.findAny(u8, hidden, &needles2) orelse 0,
            },
            .find3 => switch (impl) {
                .ours => memchr.find3(hidden, 0, 1, 2) orelse 0,
                .std => std.mem.findAny(u8, hidden, &needles3) orelse 0,
                .mem => memx.findAny(u8, hidden, &needles3) orelse 0,
            },
            .rfind => switch (impl) {
                .ours => memchr.rfind(hidden, 0) orelse 0,
                .std => std.mem.findScalarLast(u8, hidden, 0) orelse 0,
                .mem => memx.findScalarLast(u8, hidden, 0) orelse 0,
            },
            .rfind2 => switch (impl) {
                .ours => memchr.rfind2(hidden, 0, 1) orelse 0,
                .std => std.mem.findLastAny(u8, hidden, &needles2) orelse 0,
                .mem => unreachable,
            },
            .rfind3 => switch (impl) {
                .ours => memchr.rfind3(hidden, 0, 1, 2) orelse 0,
                .std => std.mem.findLastAny(u8, hidden, &needles3) orelse 0,
                .mem => unreachable,
            },
            .count => switch (impl) {
                .ours => memchr.count(hidden, 0),
                .std => std.mem.countScalar(u8, hidden, 0),
                .mem => unreachable,
            },
        };
    }
}

const Case = struct { op: Op, impl: Impl, label: []const u8 };

const cases = [_]Case{
    .{ .op = .find, .impl = .ours, .label = "Find" },
    .{ .op = .find, .impl = .std, .label = "FindStd" },
    .{ .op = .find2, .impl = .ours, .label = "Find2" },
    .{ .op = .find2, .impl = .std, .label = "Find2Std" },
    .{ .op = .find2, .impl = .mem, .label = "Find2Mem" },
    .{ .op = .find3, .impl = .ours, .label = "Find3" },
    .{ .op = .find3, .impl = .std, .label = "Find3Std" },
    .{ .op = .find3, .impl = .mem, .label = "Find3Mem" },
    .{ .op = .rfind, .impl = .ours, .label = "Rfind" },
    .{ .op = .rfind, .impl = .std, .label = "RfindStd" },
    .{ .op = .rfind, .impl = .mem, .label = "RfindMem" },
    .{ .op = .rfind2, .impl = .ours, .label = "Rfind2" },
    .{ .op = .rfind2, .impl = .std, .label = "Rfind2Std" },
    .{ .op = .rfind3, .impl = .ours, .label = "Rfind3" },
    .{ .op = .rfind3, .impl = .std, .label = "Rfind3Std" },
    .{ .op = .count, .impl = .ours, .label = "Count" },
    .{ .op = .count, .impl = .std, .label = "CountStd" },
};

fn Runner(
    comptime op: Op,
    comptime impl: Impl,
    comptime size_index: usize,
    comptime hit: bool,
) type {
    return struct {
        pub fn body(b: *testingx.B) !void {
            return run(op, impl, size_index, hit, b);
        }
    };
}

pub fn benchmarkMemchr(b: *testingx.B) !void {
    @setEvalBranchQuota(200_000);
    fill();
    inline for (cases) |case| {
        inline for (0..sizes.len) |size_index| {
            inline for ([_]bool{ true, false }) |hit| {
                const kind = comptime if (hit) "Hit" else "Miss";
                const name = comptime fmt.comptimePrint(
                    "{s}{s}{d}",
                    .{ case.label, kind, sizes[size_index] },
                );
                _ = try b.run(name, Runner(case.op, case.impl, size_index, hit).body);
            }
        }
    }
}
