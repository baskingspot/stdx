//! The sort module's benchmarks: radix against std's pdqsort and block
//! sort on 1M integers, and select against sorting the whole slice.

const std = @import("std");
const heap = std.heap;
const math = std.math;
const mem = std.mem;
const sort = std.sort;

const stdx = @import("stdx");
const sortx = stdx.sort;
const testingx = @import("testingx");

const n = 1_048_576;

fn fillRandom(comptime T: type, values: []T, seed: *u64) void {
    for (values) |*value| {
        seed.* ^= seed.* << 13;
        seed.* ^= seed.* >> 7;
        seed.* ^= seed.* << 17;
        value.* = @bitCast(@as(@Int(.unsigned, @bitSizeOf(T)), @truncate(seed.*)));
    }
}

fn runSort(
    b: *testingx.B,
    base: []const u32,
    items: []u32,
    scratch: []u32,
    comptime f: fn ([]u32, []u32) void,
) !void {
    while (try b.loop()) {
        @memcpy(items, base);
        f(items, scratch);
    }
    b.keepAlive(items[0]);
}

fn radixU32(items: []u32, scratch: []u32) void {
    sortx.radixAssumeCapacity(u32, items, scratch);
}

fn pdqU32(items: []u32, _: []u32) void {
    mem.sortUnstable(u32, items, {}, sort.asc(u32));
}

fn blockU32(items: []u32, _: []u32) void {
    mem.sort(u32, items, {}, sort.asc(u32));
}

pub fn benchmarkRadixU32Random(b: *testingx.B) !void {
    const allocator = heap.page_allocator;
    const base = try allocator.alloc(u32, n);
    defer allocator.free(base);
    const items = try allocator.alloc(u32, n);
    defer allocator.free(items);
    const scratch = try allocator.alloc(u32, n);
    defer allocator.free(scratch);
    var seed: u64 = 0x12345678;
    fillRandom(u32, base, &seed);
    try runSort(b, base, items, scratch, radixU32);
}

pub fn benchmarkPdqU32Random(b: *testingx.B) !void {
    const allocator = heap.page_allocator;
    const base = try allocator.alloc(u32, n);
    defer allocator.free(base);
    const items = try allocator.alloc(u32, n);
    defer allocator.free(items);
    var seed: u64 = 0x12345678;
    fillRandom(u32, base, &seed);
    try runSort(b, base, items, &.{}, pdqU32);
}

pub fn benchmarkBlockU32Random(b: *testingx.B) !void {
    const allocator = heap.page_allocator;
    const base = try allocator.alloc(u32, n);
    defer allocator.free(base);
    const items = try allocator.alloc(u32, n);
    defer allocator.free(items);
    var seed: u64 = 0x12345678;
    fillRandom(u32, base, &seed);
    try runSort(b, base, items, &.{}, blockU32);
}

pub fn benchmarkRadixU32Sorted(b: *testingx.B) !void {
    const allocator = heap.page_allocator;
    const base = try allocator.alloc(u32, n);
    defer allocator.free(base);
    const items = try allocator.alloc(u32, n);
    defer allocator.free(items);
    const scratch = try allocator.alloc(u32, n);
    defer allocator.free(scratch);
    for (base, 0..) |*value, i| value.* = @intCast(i);
    try runSort(b, base, items, scratch, radixU32);
}

pub fn benchmarkPdqU32Sorted(b: *testingx.B) !void {
    const allocator = heap.page_allocator;
    const base = try allocator.alloc(u32, n);
    defer allocator.free(base);
    const items = try allocator.alloc(u32, n);
    defer allocator.free(items);
    for (base, 0..) |*value, i| value.* = @intCast(i);
    try runSort(b, base, items, &.{}, pdqU32);
}

pub fn benchmarkRadixU64Random(b: *testingx.B) !void {
    try benchRadixU64(b, math.maxInt(u64));
}

pub fn benchmarkRadixU64Low20Bits(b: *testingx.B) !void {
    try benchRadixU64(b, math.maxInt(u20));
}

pub fn benchmarkRadixU64Sparse(b: *testingx.B) !void {
    // One variable bit per digit. Every pass hits just two counters.
    try benchRadixU64(b, 0x8008_0100_0080_0801);
}

fn benchRadixU64(b: *testingx.B, comptime mask: u64) !void {
    const gpa = heap.page_allocator;
    const base = try gpa.alloc(u64, n);
    defer gpa.free(base);
    const items = try gpa.alloc(u64, n);
    defer gpa.free(items);
    const scratch = try gpa.alloc(u64, n);
    defer gpa.free(scratch);
    var seed: u64 = 0xabcdef0123456789;
    fillRandom(u64, base, &seed);
    for (base) |*value| value.* &= mask;

    while (try b.loop()) {
        @memcpy(items, base);
        sortx.radixAssumeCapacity(u64, items, scratch);
    }
    b.keepAlive(items[0]);
}

pub fn benchmarkPdqU64Random(b: *testingx.B) !void {
    const allocator = heap.page_allocator;
    const base = try allocator.alloc(u64, n);
    defer allocator.free(base);
    const items = try allocator.alloc(u64, n);
    defer allocator.free(items);
    var seed: u64 = 0xabcdef0123456789;
    fillRandom(u64, base, &seed);

    while (try b.loop()) {
        @memcpy(items, base);
        mem.sortUnstable(u64, items, {}, sort.asc(u64));
    }
    b.keepAlive(items[0]);
}

pub fn benchmarkSelectMedian(b: *testingx.B) !void {
    const allocator = heap.page_allocator;
    const base = try allocator.alloc(u32, n);
    defer allocator.free(base);
    const items = try allocator.alloc(u32, n);
    defer allocator.free(items);
    var seed: u64 = 0x12345678;
    fillRandom(u32, base, &seed);

    var sink: u32 = 0;
    defer b.keepAlive(sink);
    while (try b.loop()) {
        @memcpy(items, base);
        sink +%= sortx.select(u32, items, n / 2, {}, sort.asc(u32));
    }
}

pub fn benchmarkSortMedian(b: *testingx.B) !void {
    const allocator = heap.page_allocator;
    const base = try allocator.alloc(u32, n);
    defer allocator.free(base);
    const items = try allocator.alloc(u32, n);
    defer allocator.free(items);
    var seed: u64 = 0x12345678;
    fillRandom(u32, base, &seed);

    var sink: u32 = 0;
    defer b.keepAlive(sink);
    while (try b.loop()) {
        @memcpy(items, base);
        mem.sortUnstable(u32, items, {}, sort.asc(u32));
        sink +%= items[n / 2];
    }
}
