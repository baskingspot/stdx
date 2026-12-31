//! The memmem module's benchmarks: one-shot and reused `Finder` against
//! `std.mem.find` on 50-, 1024-, and 102400-byte haystacks in five shapes.
//!
//! `hit` embeds a 16-byte needle near the end of an a/b/c repeating filler.
//! `miss` uses the same filler with no embedded needle. `adverse` is an
//! all-'a' haystack against a fifteen-'a' needle ending in 'b': the periodic
//! case where a skip-table search compares a long prefix at every position.
//! `dense` keeps the anchor byte present at every position while the left half
//! mismatches, and `periodic` is a periodic near match whose anchor is dense.
//! The reuse row keeps one `Finder` across the timed loop; one-shot rebuilds
//! the factorization on every iteration.

const std = @import("std");

const stdx = @import("stdx");
const memmem = stdx.memmem;
const testingx = @import("testingx");

const Case = enum { hit, miss, adverse, dense, periodic };
const Variant = enum { oneshot, reuse, std };
const cases = [_]Case{ .hit, .miss, .adverse, .dense, .periodic };
const variants = [_]Variant{ .oneshot, .reuse, .std };
const sizes = [_]usize{ 50, 1024, 102400 };
const size_names = [_][]const u8{ "50", "1024", "102400" };

const hit_needle: []const u8 = "0123456789ABCDEF";
const adverse_needle: []const u8 = "aaaaaaaaaaaaaaab";
const dense_needle: []const u8 = "baaaaaaaaaaaaaaa";
const periodic_needle: []const u8 = "abababababababab";
const periodic_block = "abababababababac";

var hit_50: [50]u8 = undefined;
var hit_1024: [1024]u8 = undefined;
var hit_102400: [102400]u8 = undefined;
var miss_text: [102400]u8 = undefined;
var adverse_text: [102400]u8 = undefined;
var periodic_text: [102400]u8 = undefined;
var filled = false;

fn fillFiller(buffer: []u8) void {
    for (buffer, 0..) |*byte, index| {
        byte.* = 'a' + @as(u8, @intCast(index % 3));
    }
}

fn hitOffset(size: usize) usize {
    return size - hit_needle.len - size / 10;
}

fn fillText(buffer: []u8, embed_at: usize) void {
    fillFiller(buffer);
    @memcpy(buffer[embed_at..][0..hit_needle.len], hit_needle);
}

fn fill() void {
    if (filled) return;
    fillText(hit_50[0..], hitOffset(50));
    fillText(hit_1024[0..], hitOffset(1024));
    fillText(hit_102400[0..], hitOffset(102400));
    fillFiller(miss_text[0..]);
    @memset(&adverse_text, 'a');
    for (&periodic_text, 0..) |*byte, index| {
        byte.* = periodic_block[index % periodic_block.len];
    }
    filled = true;
}

fn haystackFor(comptime case: Case, comptime size: usize) []const u8 {
    return switch (case) {
        .hit => switch (size) {
            50 => hit_50[0..],
            1024 => hit_1024[0..],
            else => hit_102400[0..],
        },
        .miss => miss_text[0..size],
        .adverse, .dense => adverse_text[0..size],
        .periodic => periodic_text[0..size],
    };
}

fn needleFor(comptime case: Case) []const u8 {
    return switch (case) {
        .adverse => adverse_needle,
        .dense => dense_needle,
        .periodic => periodic_needle,
        else => hit_needle,
    };
}

fn Runner(comptime size: usize, comptime case: Case, comptime variant: Variant) type {
    return struct {
        fn run(b: *testingx.B) !void {
            fill();
            const haystack = haystackFor(case, size);
            const needle = needleFor(case);
            const finder: memmem.Finder = .init(needle);
            b.setBytes(@intCast(size));
            var sink: usize = 0;
            defer b.keepAlive(sink);
            while (try b.loop()) {
                const hidden = b.blackBox(haystack);
                sink +%= switch (variant) {
                    .oneshot => memmem.find(hidden, b.blackBox(needle)) orelse 0,
                    .reuse => finder.find(hidden) orelse 0,
                    .std => std.mem.find(u8, hidden, b.blackBox(needle)) orelse 0,
                };
            }
        }
    };
}

pub fn benchmarkMemmem(b: *testingx.B) !void {
    fill();
    inline for (sizes, size_names) |size, size_name| {
        inline for (cases) |case| {
            inline for (variants) |variant| {
                const name = size_name ++ "/" ++ @tagName(case) ++ "/" ++ @tagName(variant);
                _ = try b.run(name, Runner(size, case, variant).run);
            }
        }
    }
}
