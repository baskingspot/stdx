//! Io-less secure randomness: a per-thread CSPRNG, lazily seeded once
//! from the platform's secure source — the behavior of `Io.random`
//! without the `Io`. A failed seed is fatal: there is no fallback that
//! preserves the guarantee.
//!
//! Thread-safety comes from isolation, std's own mechanism: every
//! thread owns its generator, seeded on its first `fill`, so there are
//! no locks and no atomics anywhere. The first `fill` on a thread pays
//! one syscall for the seed; every later `fill` is ChaCha out of
//! thread-local state, and no RNG state is shared to steal.

const std = @import("std");
const panic = std.debug.panic;
const math = std.math;
const mem = std.mem;
const DefaultCsprng = std.Random.DefaultCsprng;
const testing = std.testing;
const builtin = @import("builtin");

const posix = @import("posix.zig");

comptime {
    switch (builtin.os.tag) {
        .linux, .macos => {},
        else => @compileError("random supports Linux and macOS"),
    }
}

/// A lazily initialized `std.Random.DefaultCsprng`, mirroring the
/// wrapper `Io.Threaded` keeps per thread. `maxInt(usize)` offset means
/// never seeded — an impossible value doing sentinel duty.
const Csprng = struct {
    rng: DefaultCsprng,

    const uninitialized: Csprng = .{ .rng = .{
        .state = undefined,
        .offset = math.maxInt(usize),
    } };

    fn isInitialized(self: *const Csprng) bool {
        return self.rng.offset != math.maxInt(usize);
    }
};

threadlocal var csprng: Csprng = .uninitialized;

/// Fill `buffer` with cryptographically secure random bytes from the
/// thread's lazily seeded CSPRNG. Never fails; thread-safe by
/// isolation.
pub fn fill(buffer: []u8) void {
    if (!csprng.isInitialized()) {
        @branchHint(.cold);
        seedSlow();
    }
    if (!fillCurrentBlock(&csprng.rng, buffer)) {
        @branchHint(.cold);
        fillSlow(&csprng.rng, buffer);
    }
}

// `DefaultCsprng` is ChaCha: its state holds the 32-byte key followed by
// the 480 bytes of output the stream left for `fill`. The in-block copy is
// the fast path; a refill stays out of line in `fillSlow`.
const key_length = DefaultCsprng.secret_seed_length;

inline fn fillCurrentBlock(rng: *DefaultCsprng, buffer: []u8) bool {
    const bytes = rng.state[key_length..];
    const offset = rng.offset;
    if (buffer.len > bytes.len - offset) return false;
    @memcpy(buffer, bytes[offset..][0..buffer.len]);
    @memset(bytes[offset..][0..buffer.len], 0);
    rng.offset = offset + buffer.len;
    return true;
}

noinline fn fillSlow(rng: *DefaultCsprng, buffer: []u8) void {
    @branchHint(.cold);
    rng.fill(buffer);
}

// Outlined so the fast path stays small: seeding reads the OS, builds the
// ChaCha state, and copies it into thread-local storage.
noinline fn seedSlow() void {
    @branchHint(.cold);
    var seed: [key_length]u8 = undefined;
    secureFill(&seed);
    csprng.rng = .init(seed);
}

/// One draw from the platform's secure source, for the seed.
fn secureFill(buffer: []u8) void {
    posix.fillRandom(buffer) catch panic(
        "stdx: OS CSPRNG unavailable; no secure entropy source",
        .{},
    );
}

test fill {
    // Shape, not values: two draws differ, and the thread's generator
    // is seeded after the first.
    var a: [16]u8 = @splat(0);
    var b: [16]u8 = @splat(0);
    fill(&a);
    try testing.expect(csprng.isInitialized());
    fill(&b);
    try testing.expect(!mem.eql(u8, &a, &b));

    // Zero-length fills are fine: the generator runs, nothing writes.
    fill(&.{});

    // Larger than one ChaCha block, to exercise the multi-block path.
    var big: [256]u8 = @splat(0);
    fill(&big);
    try testing.expect(!mem.eql(u8, big[0..64], big[64..128]));
}

test "the in-block fast path matches ChaCha fill" {
    var ours: DefaultCsprng = .init(@splat(0x5a));
    var reference: DefaultCsprng = .init(@splat(0x5a));
    const sizes = [_]usize{ 0, 1, 31, 64, 100, 479, 480, 481, 1024, 17, 512, 7 };
    for (sizes) |len| {
        var a: [1024]u8 = undefined;
        var b: [1024]u8 = undefined;
        if (!fillCurrentBlock(&ours, a[0..len])) fillSlow(&ours, a[0..len]);
        reference.fill(b[0..len]);
        try testing.expectEqualSlices(u8, b[0..len], a[0..len]);
    }
}
