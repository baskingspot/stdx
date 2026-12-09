//! The set module's benchmarks: the allocator-backed form, which is the one
//! with the interesting costs. The bounded form stores what
//! `bounded_array_hash_map.Auto` stores, and its rows are that module's.

const testingx = @import("testingx");

const stdx = @import("stdx");
const set = stdx.set;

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
