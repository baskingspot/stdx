//! The hash module's benchmarks: RapidHash against Wyhash, the incumbent,
//! and XXH3-128 on small keys (4/8/16 bytes, the author's own workload
//! shape) and a 16 KiB buffer, and CRC-32C over a 64 KiB buffer, where the
//! number that matters is bytes per second.

const std = @import("std");

const stdx = @import("stdx");
const crc32c = stdx.hash.crc32c;
const RapidHash = stdx.hash.RapidHash;
const xxhash3_128 = stdx.hash.XxHash3_128;
const testingx = @import("testingx");

// The small-key workload cycles 4/8/16-byte slices of a fixed 4096-key
// table, the large one hashes a single 16 KiB buffer. Each implementation
// gets its own timed loop — the names pair up, the hashes never
// interleave.
const hash_keys = blk: {
    @setEvalBranchQuota(100_000);
    var keys: [4096][16]u8 = undefined;
    var state: u64 = 0x2545f4914f6a03d5;
    for (&keys) |*key| {
        for (key) |*byte| {
            state = state *% 6364136223846793005 +% 1442695040888963407;
            byte.* = @truncate(state >> 32);
        }
    }
    break :blk keys;
};

const hash_key_lens = [_]usize{ 4, 8, 16 };

const hash_large_len = 16 * 1024;

const hash_large = blk: {
    @setEvalBranchQuota(100_000);
    var data: [hash_large_len]u8 = undefined;
    var state: u64 = 0x2545f4914f6a03d5;
    for (&data) |*byte| {
        state = state *% 6364136223846793005 +% 1442695040888963407;
        byte.* = @truncate(state >> 32);
    }
    break :blk data;
};

// The checksum's input is a 64 KiB block: large enough that the bulk loop
// dominates the tail, which is what the throughput number should measure.
const crc_len = 64 * 1024;

const crc_large = blk: {
    @setEvalBranchQuota(100_000);
    var data: [crc_len]u8 = undefined;
    var state: u64 = 0x2545f4914f6a03d5;
    for (&data) |*byte| {
        state = state *% 6364136223846793005 +% 1442695040888963407;
        byte.* = @truncate(state >> 32);
    }
    break :blk data;
};

pub fn benchmarkCrc32cLarge(b: *testingx.B) !void {
    b.setBytes(crc_len);
    var sink: u32 = 0;
    defer b.keepAlive(sink);
    while (try b.loop()) {
        sink +%= crc32c.hash(b.blackBox(&crc_large));
    }
}

pub fn benchmarkRapidhashSmall(b: *testingx.B) !void {
    var sink: u64 = 0;
    defer b.keepAlive(sink);
    var i: usize = 0;
    while (try b.loop()) {
        const key: []const u8 = b.blackBox(&hash_keys[i & (hash_keys.len - 1)]);
        sink +%= RapidHash.hash(0, key[0..hash_key_lens[i % hash_key_lens.len]]);
        i += 1;
    }
}

pub fn benchmarkWyhashSmall(b: *testingx.B) !void {
    var sink: u64 = 0;
    defer b.keepAlive(sink);
    var i: usize = 0;
    while (try b.loop()) {
        const key: []const u8 = b.blackBox(&hash_keys[i & (hash_keys.len - 1)]);
        sink +%= std.hash.Wyhash.hash(0, key[0..hash_key_lens[i % hash_key_lens.len]]);
        i += 1;
    }
}

pub fn benchmarkRapidhashLarge(b: *testingx.B) !void {
    var sink: u64 = 0;
    defer b.keepAlive(sink);
    while (try b.loop()) {
        sink +%= RapidHash.hash(0, b.blackBox(&hash_large));
    }
}

pub fn benchmarkWyhashLarge(b: *testingx.B) !void {
    var sink: u64 = 0;
    defer b.keepAlive(sink);
    while (try b.loop()) {
        sink +%= std.hash.Wyhash.hash(0, b.blackBox(&hash_large));
    }
}

pub fn benchmarkXxh3Small(b: *testingx.B) !void {
    var sink: u128 = 0;
    defer b.keepAlive(sink);
    var i: usize = 0;
    while (try b.loop()) {
        const key: []const u8 = b.blackBox(&hash_keys[i & (hash_keys.len - 1)]);
        sink +%= xxhash3_128.hash(0, key[0..hash_key_lens[i % hash_key_lens.len]]);
        i += 1;
    }
}

pub fn benchmarkXxh3Large(b: *testingx.B) !void {
    b.setBytes(hash_large_len);
    var sink: u128 = 0;
    defer b.keepAlive(sink);
    while (try b.loop()) {
        sink +%= xxhash3_128.hash(0, b.blackBox(&hash_large));
    }
}
