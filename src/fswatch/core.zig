//! Bounded handoff from a native watcher backend to its single consumer.
//!
//! Backends translate native records into root-relative hints and call `push`.
//! The queue allocates all storage at `init`, so `push` copies path bytes
//! without allocating and overflow cannot grow memory. A full batch drops its
//! hints and latches `.rescan`, which tells the consumer to scan the whole root
//! instead.
//!
//! A loss dominates any hint batch. `root_changed` outranks `rebuild`, which
//! outranks `rescan`. `take` consumes a rescan; `rebuild` and `root_changed`
//! remain latched because each requires deinit before another scan. The queue
//! alternates between two buffers, so hints pushed while a batch is held land
//! in the other buffer and the held slice stays unchanged until the next
//! `take` or `deinit`.
//!
//! The queue has no lock. The consumer serializes every call and synchronizes
//! with native callbacks outside this type.

const std = @import("std");
const assert = std.debug.assert;
const mem = std.mem;
const Allocator = std.mem.Allocator;
const meta = std.meta;
const testing = std.testing;

/// Options fixed at `Queue.init`. Backends also read `max_dirs` for their own
/// watch table. Fields have no defaults; use `Options.default` as the base.
pub const Options = struct {
    /// Linux watch-table directory limit. Other backends ignore it.
    max_dirs: u32,
    /// Maximum number of hints in one pending batch.
    max_changes: u32,
    /// Maximum total path bytes in one pending batch.
    max_bytes: u32,

    pub const default: Options = .{
        .max_dirs = 65_536,
        .max_changes = 1_024,
        .max_bytes = 65_536,
    };
};

/// One root-relative change hint. `push` copies the bytes.
pub const Change = union(enum) {
    /// One path changed or disappeared.
    path: []const u8,
    /// A directory subtree needs a refresh.
    subtree: []const u8,
};

/// One delivery from `take`. `changes` borrows queue storage until the next
/// `take` or `deinit`.
pub const Batch = union(enum) {
    changes: []const Change,
    /// Scan the whole root without rebuilding native coverage.
    rescan,
    /// Native coverage is incomplete or unknown. Deinit and rebuild.
    rebuild,
    /// The root binding is invalid. Deinit the watcher.
    root_changed,
};

/// Loss states in increasing severity.
pub const Loss = enum {
    /// The hint list dropped while native coverage stayed complete.
    rescan,
    /// Native coverage is incomplete or unknown.
    rebuild,
    /// The root was lost or replaced.
    root_changed,
};

/// Fixed-capacity change queue owned by one backend. Callers serialize access.
pub const Queue = struct {
    const Buffer = struct {
        changes: []Change,
        bytes: []u8,
        count: u32,
        used: u32,

        fn init(gpa: Allocator, options: Options) !Buffer {
            const changes = try gpa.alloc(Change, options.max_changes);
            errdefer gpa.free(changes);
            const bytes = try gpa.alloc(u8, options.max_bytes);
            return .{ .changes = changes, .bytes = bytes, .count = 0, .used = 0 };
        }

        fn deinit(self: *Buffer, gpa: Allocator) void {
            gpa.free(self.changes);
            gpa.free(self.bytes);
            self.* = undefined;
        }

        fn reset(self: *Buffer) void {
            self.count = 0;
            self.used = 0;
        }
    };

    gpa: Allocator,
    options: Options,
    buffers: [2]Buffer,
    /// Buffer accepting `push` calls. The other buffer holds the most recent
    /// returned slice and stays untouched until a take flips back to it.
    write_index: u1,
    loss: ?Loss,

    pub fn init(gpa: Allocator, options: Options) !Queue {
        var first: Buffer = try .init(gpa, options);
        errdefer first.deinit(gpa);
        const second: Buffer = try .init(gpa, options);
        return .{
            .gpa = gpa,
            .options = options,
            .buffers = .{ first, second },
            .write_index = 0,
            .loss = null,
        };
    }

    pub fn deinit(self: *Queue) void {
        self.buffers[0].deinit(self.gpa);
        self.buffers[1].deinit(self.gpa);
        self.* = undefined;
    }

    /// Copy a hint into the pending batch. An empty relative path or a batch
    /// that would exceed `max_changes` or `max_bytes` latches `.rescan`. When
    /// a loss is already latched the new hint is dropped because the loss
    /// dominates it.
    pub fn push(self: *Queue, change: Change) void {
        const bytes = switch (change) {
            .path => |path| path,
            .subtree => |subtree| subtree,
        };
        if (bytes.len == 0) return self.lose(.rescan);
        if (self.loss != null) return;
        const buffer = &self.buffers[self.write_index];
        // A create, write and close often describe one entry. Fold only
        // adjacent hints so the callback never searches the whole batch.
        if (buffer.count != 0) {
            const previous = &buffer.changes[buffer.count - 1];
            const path = switch (previous.*) {
                .path, .subtree => |p| p,
            };
            if (mem.eql(u8, path, bytes)) {
                if (change == .subtree) previous.* = .{ .subtree = path };
                return;
            }
        }
        if (buffer.count == self.options.max_changes) return self.lose(.rescan);
        const used: usize = buffer.used;
        if (bytes.len > buffer.bytes.len - used) return self.lose(.rescan);
        const dest = buffer.bytes[used..][0..bytes.len];
        @memcpy(dest, bytes);
        const index: usize = buffer.count;
        buffer.changes[index] = switch (change) {
            .path => .{ .path = dest },
            .subtree => .{ .subtree = dest },
        };
        buffer.count += 1;
        buffer.used = @intCast(used + bytes.len);
    }

    /// Latch a loss, keeping the strongest state already held. This never
    /// touches a held batch.
    pub fn lose(self: *Queue, loss: Loss) void {
        if (self.loss) |current| {
            if (@backingInt(current) >= @backingInt(loss)) return;
        }
        self.loss = loss;
    }

    /// True when the next `take` returns a batch.
    pub fn pending(self: *const Queue) bool {
        if (self.loss != null) return true;
        return self.buffers[self.write_index].count != 0;
    }

    /// Return the pending loss or hint batch, or null when drained. The
    /// returned slice stays valid until the next `take` or `deinit`. A taken
    /// `.rescan` is consumed; `.rebuild` and `.root_changed` stay latched.
    pub fn take(self: *Queue) ?Batch {
        if (self.loss) |loss| {
            self.buffers[0].reset();
            self.buffers[1].reset();
            self.write_index = 0;
            if (loss == .rescan) self.loss = null;
            return switch (loss) {
                .rescan => .rescan,
                .rebuild => .rebuild,
                .root_changed => .root_changed,
            };
        }
        const result_index = self.write_index;
        const result = &self.buffers[result_index];
        if (result.count == 0) return null;
        const next_index = result_index ^ 1;
        assert(self.buffers[next_index].count == 0);
        assert(self.buffers[next_index].used == 0);
        const changes = result.changes[0..result.count];
        self.write_index = next_index;
        result.reset();
        return .{ .changes = changes };
    }
};

fn bounded(max_changes: u32, max_bytes: u32) Options {
    return .{ .max_dirs = 8, .max_changes = max_changes, .max_bytes = max_bytes };
}

fn expectBatchTag(batch: ?Batch, tag: meta.Tag(Batch)) !void {
    const actual = batch orelse return error.TestUnexpectedNull;
    try testing.expectEqual(tag, meta.activeTag(actual));
}

test "Options.default carries the contract defaults" {
    try testing.expectEqual(@as(u32, 65_536), Options.default.max_dirs);
    try testing.expectEqual(@as(u32, 1_024), Options.default.max_changes);
    try testing.expectEqual(@as(u32, 65_536), Options.default.max_bytes);
}

test "push copies bytes and keeps the change tag" {
    var queue: Queue = try .init(testing.allocator, bounded(4, 32));
    defer queue.deinit();

    var path: [9]u8 = "dir/a.txt".*;
    var subtree: [7]u8 = "dir/sub".*;
    queue.push(.{ .path = &path });
    queue.push(.{ .subtree = &subtree });
    @memset(&path, 'x');
    @memset(&subtree, 'y');

    try testing.expect(queue.pending());
    const batch = queue.take() orelse return error.TestUnexpectedNull;
    try expectBatchTag(batch, .changes);
    const changes = batch.changes;
    try testing.expectEqual(@as(usize, 2), changes.len);
    try testing.expectEqual(Change.path, meta.activeTag(changes[0]));
    try testing.expectEqualStrings("dir/a.txt", changes[0].path);
    try testing.expectEqual(Change.subtree, meta.activeTag(changes[1]));
    try testing.expectEqualStrings("dir/sub", changes[1].subtree);
    try testing.expect(!queue.pending());
    try testing.expect(queue.take() == null);
}

test "empty relative path latches rescan" {
    var queue: Queue = try .init(testing.allocator, bounded(4, 32));
    defer queue.deinit();

    queue.push(.{ .path = "" });
    try expectBatchTag(queue.take(), .rescan);
    try testing.expect(queue.take() == null);

    queue.push(.{ .subtree = "" });
    try expectBatchTag(queue.take(), .rescan);
}

test "change count overflow latches rescan and drops the batch" {
    var queue: Queue = try .init(testing.allocator, bounded(2, 32));
    defer queue.deinit();

    queue.push(.{ .path = "a" });
    queue.push(.{ .path = "b" });
    queue.push(.{ .path = "c" });
    try testing.expect(queue.pending());

    try expectBatchTag(queue.take(), .rescan);
    try testing.expect(!queue.pending());
    try testing.expect(queue.take() == null);
}

test "byte overflow latches rescan at the exact boundary" {
    var queue: Queue = try .init(testing.allocator, bounded(4, 5));
    defer queue.deinit();

    queue.push(.{ .path = "abc" });
    queue.push(.{ .path = "de" });
    const batch = queue.take() orelse return error.TestUnexpectedNull;
    try testing.expectEqual(@as(usize, 2), batch.changes.len);
    try testing.expectEqualStrings("abc", batch.changes[0].path);
    try testing.expectEqualStrings("de", batch.changes[1].path);

    queue.push(.{ .path = "abc" });
    queue.push(.{ .path = "def" });
    try expectBatchTag(queue.take(), .rescan);
    try testing.expect(queue.take() == null);
}

test "zero capacity accepts init and every hint latches rescan" {
    var queue: Queue = try .init(testing.allocator, bounded(0, 0));
    defer queue.deinit();

    try testing.expect(!queue.pending());
    try testing.expect(queue.take() == null);
    queue.push(.{ .path = "a" });
    try expectBatchTag(queue.take(), .rescan);
    queue.push(.{ .subtree = "b" });
    try expectBatchTag(queue.take(), .rescan);
}

test "loss dominates queued changes" {
    var queue: Queue = try .init(testing.allocator, bounded(4, 32));
    defer queue.deinit();

    queue.push(.{ .path = "a" });
    queue.lose(.rescan);
    try expectBatchTag(queue.take(), .rescan);
    try testing.expect(queue.take() == null);

    queue.push(.{ .path = "b" });
    queue.lose(.rebuild);
    try expectBatchTag(queue.take(), .rebuild);
    try expectBatchTag(queue.take(), .rebuild);
}

test "loss precedence and sticky terminal states" {
    var queue: Queue = try .init(testing.allocator, bounded(4, 32));
    defer queue.deinit();

    queue.lose(.rescan);
    queue.lose(.rebuild);
    try expectBatchTag(queue.take(), .rebuild);
    try expectBatchTag(queue.take(), .rebuild);
    queue.lose(.rescan);
    try expectBatchTag(queue.take(), .rebuild);
    queue.lose(.root_changed);
    try expectBatchTag(queue.take(), .root_changed);

    queue.lose(.rebuild);
    queue.lose(.rescan);
    try testing.expect(queue.pending());
    try expectBatchTag(queue.take(), .root_changed);

    queue.push(.{ .path = "ignored" });
    try expectBatchTag(queue.take(), .root_changed);
    try expectBatchTag(queue.take(), .root_changed);
}

test "a second rescan loss during the scan stays pending" {
    var queue: Queue = try .init(testing.allocator, bounded(4, 32));
    defer queue.deinit();

    queue.lose(.rescan);
    try expectBatchTag(queue.take(), .rescan);
    try testing.expect(!queue.pending());
    queue.lose(.rescan);
    try testing.expect(queue.pending());
    try expectBatchTag(queue.take(), .rescan);
    try testing.expect(queue.take() == null);

    queue.lose(.rescan);
    try expectBatchTag(queue.take(), .rescan);
    queue.lose(.rebuild);
    try expectBatchTag(queue.take(), .rebuild);
    try expectBatchTag(queue.take(), .rebuild);
}

test "held changes stay intact while new changes accumulate" {
    var queue: Queue = try .init(testing.allocator, bounded(4, 32));
    defer queue.deinit();

    queue.push(.{ .path = "one" });
    const first = queue.take() orelse return error.TestUnexpectedNull;
    try testing.expectEqual(@as(usize, 1), first.changes.len);

    queue.push(.{ .path = "two" });
    queue.push(.{ .subtree = "three" });
    // The held batch lives in the other buffer and must not change yet.
    try testing.expectEqual(@as(usize, 1), first.changes.len);
    try testing.expectEqualStrings("one", first.changes[0].path);

    const second = queue.take() orelse return error.TestUnexpectedNull;
    try testing.expectEqual(@as(usize, 2), second.changes.len);
    try testing.expectEqualStrings("two", second.changes[0].path);
    try testing.expectEqualStrings("three", second.changes[1].subtree);

    // The first buffer is reused for the third batch.
    queue.push(.{ .path = "four" });
    const third = queue.take() orelse return error.TestUnexpectedNull;
    try testing.expectEqual(@as(usize, 1), third.changes.len);
    try testing.expectEqualStrings("four", third.changes[0].path);
}

test "held changes survive a loss and overflow until the next take" {
    var queue: Queue = try .init(testing.allocator, bounded(1, 8));
    defer queue.deinit();

    queue.push(.{ .path = "a" });
    const held = queue.take() orelse return error.TestUnexpectedNull;
    try testing.expectEqualStrings("a", held.changes[0].path);

    queue.lose(.rescan);
    queue.push(.{ .path = "b" });
    try testing.expectEqualStrings("a", held.changes[0].path);
    try expectBatchTag(queue.take(), .rescan);
    try testing.expect(queue.take() == null);

    queue.push(.{ .path = "c" });
    const held_again = queue.take() orelse return error.TestUnexpectedNull;
    try testing.expectEqualStrings("c", held_again.changes[0].path);
    queue.push(.{ .path = "d" });
    queue.push(.{ .path = "e" });
    try testing.expectEqualStrings("c", held_again.changes[0].path);
    try expectBatchTag(queue.take(), .rescan);
}

test "held changes stay intact across a terminal loss" {
    var queue: Queue = try .init(testing.allocator, bounded(4, 32));
    defer queue.deinit();

    queue.push(.{ .path = "a" });
    const held = queue.take() orelse return error.TestUnexpectedNull;
    try testing.expectEqualStrings("a", held.changes[0].path);

    queue.lose(.rebuild);
    queue.push(.{ .path = "b" });
    try testing.expectEqualStrings("a", held.changes[0].path);
    try expectBatchTag(queue.take(), .rebuild);
    try expectBatchTag(queue.take(), .rebuild);
}

test "init frees partial allocations on every allocation failure" {
    const options = bounded(4, 32);
    var failed_any = false;
    var fail_index: usize = 0;
    while (true) : (fail_index += 1) {
        var failing: testing.FailingAllocator = .init(testing.allocator, .{
            .fail_index = fail_index,
        });
        const result = Queue.init(failing.allocator(), options);
        if (result) |initial| {
            var queue = initial;
            queue.deinit();
            try testing.expect(!failing.has_induced_failure);
            break;
        } else |err| {
            failed_any = true;
            try testing.expectEqual(error.OutOfMemory, err);
            try testing.expect(failing.has_induced_failure);
        }
    }
    try testing.expect(failed_any);
}

test "push and take do not allocate after init" {
    var failing: testing.FailingAllocator = .init(testing.allocator, .{});
    var queue: Queue = try .init(failing.allocator(), bounded(4, 32));
    defer queue.deinit();

    const allocations = failing.allocations;
    failing.fail_index = failing.alloc_index;
    queue.push(.{ .path = "one" });
    queue.push(.{ .subtree = "two" });
    queue.lose(.rescan);
    _ = queue.take();
    _ = queue.take();
    try testing.expectEqual(allocations, failing.allocations);
}

test "adjacent changes to one path take one slot and keep the widest scope" {
    var queue: Queue = try .init(testing.allocator, bounded(1, 3));
    defer queue.deinit();
    queue.push(.{ .path = "src" });
    queue.push(.{ .subtree = "src" });
    queue.push(.{ .path = "src" });
    const batch = queue.take().?;
    try expectBatchTag(batch, .changes);
    try testing.expectEqual(1, batch.changes.len);
    try testing.expectEqualStrings("src", batch.changes[0].subtree);
}
