//! Synchronization without `std.Io`: a futex mutex and a once guard.
//!
//! `std.Io.Mutex` blocks through the caller's `Io`, so a C-ABI library that
//! cannot take an `Io` or start `Io.Threaded` has no mutex in std. `Mutex`
//! is the three-state lock under `std.Io.Mutex` with the wait done directly:
//! Linux `futex` and macOS `__ulock_wait`/`__ulock_wake`, with a spin
//! fallback elsewhere.
//!
//! `Once` runs a void initializer once across threads. Its fast path is one
//! acquire load; the first caller takes the `Mutex`, and later callers wait
//! there until the initializer finishes.
//!
//! Neither type carries an `Io`, allocates, or can be canceled. A
//! contended wait sleeps in the kernel; it does not busy-spin on the futex
//! targets.

const std = @import("std");
const atomic = std.atomic;
const c = std.c;
const linux = std.os.linux;
const testing = std.testing;
const builtin = @import("builtin");

/// A non-reentrant mutex that blocks without an `Io`. Its `extern struct`
/// layout is fixed for C callers.
// ast-grep-ignore: public-struct-field-default -- zero-init: `.{}` or a C static starts unlocked
pub const Mutex = extern struct {
    state: atomic.Value(State) = .init(.unlocked),

    /// The three states of the lock.
    pub const State = enum(u32) {
        /// No thread holds the lock.
        unlocked,
        /// Held, with no waiter to wake.
        locked_once,
        /// Held, with a wake call on unlock.
        contended,
    };

    /// The unlocked mutex.
    pub const init: Mutex = .{};

    /// Take the lock if it is free, without blocking.
    pub fn tryLock(self: *Mutex) bool {
        return self.state.cmpxchgStrong(
            .unlocked,
            .locked_once,
            .acquire,
            .monotonic,
        ) == null;
    }

    /// Take the lock, blocking while another thread holds it.
    pub fn lock(self: *Mutex) void {
        const initial = self.state.cmpxchgStrong(
            .unlocked,
            .locked_once,
            .acquire,
            .monotonic,
        ) orelse {
            @branchHint(.likely);
            return;
        };
        self.lockSlow(initial);
    }

    // Outlined so the fast path stays small enough to inline at each call
    // site.
    noinline fn lockSlow(self: *Mutex, initial: State) void {
        @branchHint(.cold);
        if (initial == .contended) self.wait(.contended);
        while (self.state.swap(.contended, .acquire) != .unlocked) {
            self.wait(.contended);
        }
    }

    /// Release the lock. Calling this when the lock is not held is undefined
    /// behavior.
    pub fn unlock(self: *Mutex) void {
        switch (self.state.swap(.unlocked, .release)) {
            .unlocked => unreachable,
            .locked_once => {},
            .contended => {
                @branchHint(.cold);
                self.wake();
            },
        }
    }

    fn wait(self: *Mutex, expected: State) void {
        switch (builtin.os.tag) {
            .linux => {
                _ = linux.futex(
                    &self.state.raw,
                    .{ .cmd = .WAIT, .private = true },
                    @backingInt(expected),
                    .{ .timeout = null },
                    null,
                    0,
                );
            },
            .macos => {
                const flags: c.UL = .{
                    .op = .COMPARE_AND_WAIT,
                    .NO_ERRNO = true,
                };
                _ = c.__ulock_wait(
                    flags,
                    &self.state.raw,
                    @as(u64, @backingInt(expected)),
                    0,
                );
            },
            else => atomic.spinLoopHint(),
        }
    }

    noinline fn wake(self: *Mutex) void {
        @branchHint(.cold);
        switch (builtin.os.tag) {
            .linux => {
                _ = linux.futex(
                    &self.state.raw,
                    .{ .cmd = .WAKE, .private = true },
                    1,
                    .{ .val2 = 0 },
                    null,
                    0,
                );
            },
            .macos => {
                const flags: c.UL = .{
                    .op = .COMPARE_AND_WAIT,
                    .NO_ERRNO = true,
                };
                _ = c.__ulock_wake(flags, &self.state.raw, 0);
            },
            else => {},
        }
    }
};

/// Runs a void initializer at most once across threads, without an `Io`.
// ast-grep-ignore: public-struct-field-default -- zero-init: `.{}` or a C static starts unrun
pub const Once = extern struct {
    // The hot path reads `state` on every call. An `extern struct` keeps
    // declaration order, so the load is at offset zero.
    state: atomic.Value(State) = .init(.uninit),
    mutex: Mutex = .{},

    const State = enum(u8) {
        uninit,
        done,
    };

    /// The unrun once guard.
    pub const init: Once = .{};

    /// Run `f` once, blocking later callers until the first completes.
    pub fn call(self: *Once, comptime f: fn () void) void {
        return self.callCtx({}, struct {
            fn call(_: void) void {
                f();
            }
        }.call);
    }

    /// Run `f(ctx)` once, blocking later callers until the first completes.
    pub fn callCtx(
        self: *Once,
        ctx: anytype,
        comptime f: fn (@TypeOf(ctx)) void,
    ) void {
        if (self.state.load(.acquire) == .done) {
            @branchHint(.likely);
            return;
        }
        self.callSlow(ctx, f);
    }

    // Outlined so the fast path stays small enough to inline at each call
    // site.
    noinline fn callSlow(
        self: *Once,
        ctx: anytype,
        comptime f: fn (@TypeOf(ctx)) void,
    ) void {
        @branchHint(.cold);
        self.mutex.lock();
        defer self.mutex.unlock();
        if (self.state.load(.monotonic) == .done) return;
        f(ctx);
        self.state.store(.done, .release);
    }

    /// Whether the initializer has completed.
    pub fn isDone(self: *const Once) bool {
        return self.state.load(.acquire) == .done;
    }
};

test Mutex {
    var mutex: Mutex = .{};
    try testing.expect(mutex.tryLock());
    try testing.expect(!mutex.tryLock());
    mutex.unlock();
    try testing.expect(mutex.tryLock());
    mutex.unlock();
}

test "Mutex excludes threads" {
    const Counter = struct {
        const Self = @This();

        mutex: Mutex = .{},
        count: u32 = 0,

        fn run(self: *Self) void {
            for (0..10_000) |_| {
                self.mutex.lock();
                defer self.mutex.unlock();
                self.count += 1;
            }
        }
    };

    var counter: Counter = .{};
    var threads: [4]std.Thread = undefined;
    for (&threads) |*thread| {
        thread.* = try std.Thread.spawn(.{}, Counter.run, .{&counter});
    }
    for (threads) |thread| thread.join();
    try testing.expectEqual(@as(u32, 40_000), counter.count);
}

test Once {
    const State = struct {
        const Self = @This();

        once: Once = .{},
        calls: atomic.Value(u32) = .init(0),
        value: atomic.Value(u32) = .init(0),

        fn init(self: *Self) void {
            _ = self.calls.fetchAdd(1, .monotonic);
            var i: u32 = 0;
            while (i < 100_000) : (i += 1) atomic.spinLoopHint();
            self.value.store(42, .release);
        }

        fn run(self: *Self) void {
            self.once.callCtx(self, init);
            if (self.value.load(.acquire) != 42) unreachable;
        }
    };

    var state: State = .{};
    var threads: [4]std.Thread = undefined;
    for (&threads) |*thread| {
        thread.* = try std.Thread.spawn(.{}, State.run, .{&state});
    }
    for (threads) |thread| thread.join();

    try testing.expectEqual(@as(u32, 1), state.calls.load(.monotonic));
    try testing.expect(state.once.isDone());
}
