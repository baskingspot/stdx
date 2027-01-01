//! In-place algebra on bounded sets and allocation and lookup on growing sets.

const std = @import("std");
const comptimePrint = std.fmt.comptimePrint;

const stdx = @import("stdx");
const set = stdx.set;
const testingx = @import("testingx");

const Operation = enum { subtract, intersect };
const Remove = enum { half, first, none, all };

fn Bounded(comptime n: u32, comptime op: Operation, comptime remove: Remove) type {
    return struct {
        fn run(b: *testingx.B) !void {
            var original: set.Auto(u32, n) = .empty;
            var other: set.Auto(u32, n) = .empty;
            for (0..n) |i| {
                const key: u32 = @intCast(i);
                _ = original.addAssumeCapacity(key);
                const drop = switch (remove) {
                    .half => key % 2 == 0,
                    .first => key == 0,
                    .none => false,
                    .all => true,
                };
                if (drop == (op == .subtract)) _ = other.addAssumeCapacity(key);
            }
            if (remove == .none and op == .subtract) _ = other.addAssumeCapacity(n);

            while (try b.loop()) {
                b.stopTimer();
                var current = original;
                b.startTimer();
                switch (op) {
                    .subtract => current.subtract(b.blackBox(&other)),
                    .intersect => current.intersect(b.blackBox(&other)),
                }
                b.keepAlive(&current);
            }
        }
    };
}

/// The half rows remove alternate keys. The controls cover a single long
/// shift, no deletions and no survivors. Each row excludes the reset copy.
pub fn benchmarkBoundedSet(b: *testingx.B) !void {
    inline for (.{ Operation.subtract, Operation.intersect }) |op| {
        inline for (.{ 16, 256, 1024, 4096, 16384 }) |n| {
            const name = comptimePrint("{t}/half/{d}", .{ op, n });
            _ = try b.run(name, Bounded(n, op, .half).run);
        }
        inline for (.{ Remove.first, Remove.none, Remove.all }) |remove| {
            const name = @tagName(op) ++ "/" ++ @tagName(remove) ++ "/1024";
            _ = try b.run(name, Bounded(1024, op, remove).run);
        }
    }
}

/// 3000 keys, the same workload the map suite probes at small size, so the
/// two files stay comparable.
const key_count = 3000;

const keys = blk: {
    @setEvalBranchQuota(20000);
    var ks: [key_count]u64 = undefined;
    var state: u64 = 0x2545f4914f6a03d5;
    for (&ks) |*k| {
        state = state *% 6364136223846793005 +% 1442695040888963407;
        k.* = state;
    }
    break :blk ks;
};

/// The whole fill, including every allocation the growth needs. Each loop
/// builds a fresh set and releases it, so the row is the cost of reaching
/// 3000 keys from `empty`, not of topping up a table.
pub fn benchmarkGrowingAdd(b: *testingx.B) !void {
    var sink: u64 = 0;
    defer b.keepAlive(sink);
    while (try b.loop()) {
        var growing: set.Growing.Auto(u64) = .empty;
        defer growing.deinit(b.allocator);
        for (b.blackBox(&keys)) |key| {
            if (try growing.add(b.allocator, key)) sink +%= key;
        }
    }
}

/// Every key hits, so the row is the probe with no insert and no allocation
/// after the untimed fill.
pub fn benchmarkGrowingContains(b: *testingx.B) !void {
    var growing: set.Growing.Auto(u64) = .empty;
    defer growing.deinit(b.allocator);
    for (keys) |key| _ = try growing.add(b.allocator, key);

    var sink: u64 = 0;
    defer b.keepAlive(sink);
    while (try b.loop()) {
        for (b.blackBox(&keys)) |key| {
            if (growing.contains(key)) sink +%= key;
        }
    }
}

/// Every key misses, which is the walk a rejected key takes through the
/// table.
pub fn benchmarkGrowingContainsMiss(b: *testingx.B) !void {
    var growing: set.Growing.Auto(u64) = .empty;
    defer growing.deinit(b.allocator);
    for (keys) |key| _ = try growing.add(b.allocator, key);

    var sink: u64 = 0;
    defer b.keepAlive(sink);
    while (try b.loop()) {
        for (b.blackBox(&keys)) |key| {
            if (!growing.contains(key ^ 1)) sink +%= key;
        }
    }
}
