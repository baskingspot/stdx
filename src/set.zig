//! Sets: `bounded_array_hash_map` with `V = void` plus the set algebra
//! `Map(K, void)` does not carry, in two forms over one implementation.
//!
//! `Custom`/`Auto`/`String` are bounded. The capacity is part of the type, the
//! storage is in the value, a new key that does not fit returns
//! `error.NoSpaceLeft`, and iteration is in insertion order.
//!
//! `Growing.Custom`/`.Auto`/`.String` are the same set over
//! `std.hash_map.HashMapUnmanaged(K, void)`. The allocator is the caller's and
//! is passed to each operation that can allocate, so the set grows on demand
//! and `deinit` returns the storage. `empty` holds no storage: the first `add`
//! allocates, and a later add allocates only when the table is full. Iteration
//! order is unspecified, because the slots follow the hash.
//!
//! The algebra — `intersect`, `unite`, `subtract`, `subsetOf`, `supersetOf`,
//! `disjointWith` — is one copy in `Algebra`, so the two forms cannot answer
//! differently. All of it is in place: `intersect`, `subsetOf`, and
//! `disjointWith` iterate `self`; `unite` and `subtract` iterate `other`. No
//! operation picks the smaller side. Pass the smaller set as `other` to
//! `unite` and `subtract`, and call the other three on the smaller set.

const std = @import("std");
const hash_map = std.hash_map;
const mem = std.mem;
const Allocator = mem.Allocator;
const sort = std.sort;
const testing = std.testing;

const map_mod = @import("bounded_array_hash_map.zig");

/// The underlying bounded map's constructors, `Custom`/`Auto`/`String`
/// wrapped in set vocabulary: `add`/`remove`/`contains` over a
/// `V = void` map, plus the algebra.
pub fn Custom(comptime K: type, comptime Context: type, buffer_capacity: comptime_int) type {
    return struct {
        const Self = @This();

        const algebra = Algebra(Self);

        pub const Map = map_mod.Custom(K, void, Context, buffer_capacity);
        pub const Index = Map.Index;
        /// Maximum number of keys the set can hold.
        pub const capacity: Index = Map.capacity;
        /// The key type.
        pub const Key = K;
        /// What `add` and `unite` return when the fixed capacity cannot hold
        /// the new key.
        pub const AddError = error{NoSpaceLeft};

        map: Map,

        pub const empty: Self = .{ .map = .empty };

        pub const init: Self = .{ .map = .init };

        pub fn initContext(context: Context) Self {
            return .{ .map = .initContext(context) };
        }

        pub fn count(self: *const Self) Index {
            return self.map.count();
        }

        pub fn contains(self: *const Self, key: K) bool {
            return self.map.contains(key);
        }

        /// Add `key`. Returns true if `key` was newly added, false if
        /// already present. A new key that does not fit the fixed capacity
        /// returns error.NoSpaceLeft and is not added.
        pub fn add(self: *Self, key: K) AddError!bool {
            const result = try self.map.getOrPut(key);
            return !result.found_existing;
        }

        /// `add` without the error return. Asserts the set has room for a
        /// new key.
        pub fn addAssumeCapacity(self: *Self, key: K) bool {
            const result = self.map.getOrPutAssumeCapacity(key);
            return !result.found_existing;
        }

        /// Remove `key`. Returns false when absent. The entries after it
        /// shift forward, so the iteration order of the rest is kept.
        pub fn remove(self: *Self, key: K) bool {
            return self.map.orderedRemove(key);
        }

        pub fn clear(self: *Self) void {
            self.map.clear();
        }

        /// The keys in insertion order. Invalidated by the next add or
        /// remove.
        pub fn keys(self: *Self) []K {
            return self.map.keys();
        }

        // --- The algebra, shared with `Growing` ---

        /// Remove every key this set does not share with `other`.
        pub fn intersect(self: *Self, other: *Self) void {
            algebra.intersect(self, other);
        }

        /// Add every key of `other`. Returns error.NoSpaceLeft when self
        /// reached capacity — the adds that fit are kept.
        pub fn unite(self: *Self, other: *Self) AddError!void {
            return algebra.unite(self, null, other);
        }

        /// `unite` without the error return. Asserts room for every new key.
        pub fn uniteAssumeCapacity(self: *Self, other: *Self) void {
            var walk = other.keyWalk();
            while (walk.next()) |key| _ = self.addAssumeCapacity(key);
        }

        /// Remove every key of `other`. Returns nothing: absent keys are
        /// not an error.
        pub fn subtract(self: *Self, other: *Self) void {
            algebra.subtract(self, other);
        }

        /// Every key of `self` is in `other`.
        pub fn subsetOf(self: *Self, other: *Self) bool {
            return algebra.subsetOf(self, other);
        }

        /// Every key of `other` is in `self`.
        pub fn supersetOf(self: *Self, other: *Self) bool {
            return algebra.supersetOf(self, other);
        }

        /// No key appears in both.
        pub fn disjointWith(self: *Self, other: *Self) bool {
            return algebra.disjointWith(self, other);
        }

        // --- Storage the algebra reads ---

        const KeyWalk = struct {
            rest: []const K,

            pub fn next(walk: *KeyWalk) ?K {
                if (walk.rest.len == 0) return null;
                defer walk.rest = walk.rest[1..];
                return walk.rest[0];
            }
        };

        fn keyWalk(self: *Self) KeyWalk {
            return .{ .rest = self.keys() };
        }

        fn removeAll(self: *Self, walk: anytype) void {
            // Even for self-subtraction, the map moves no key until the walk ends.
            self.map.orderedRemoveMany(walk);
        }

        /// This form never allocates; `Algebra` takes the allocator the
        /// growing form spends, and reads this one only when it is true.
        const allocates = false;
    };
}

pub fn Auto(comptime K: type, buffer_capacity: comptime_int) type {
    return Custom(K, hash_map.AutoContext(K), buffer_capacity);
}

pub fn String(comptime buffer_capacity: comptime_int) type {
    return Custom([]const u8, hash_map.StringContext, buffer_capacity);
}

/// The allocator-backed set: the same vocabulary and the same algebra as the
/// bounded form, over `std.hash_map.HashMapUnmanaged(K, void)`, for a key
/// count that is only known at runtime.
///
/// The allocator is passed to the operations that can allocate rather than
/// stored in the value, the way `std.HashMapUnmanaged` and `swiss` do it.
/// `Context` is part of the type and must be stateless, which is the same
/// requirement `std.HashMapUnmanaged` makes of its own unmanaged operations.
pub const Growing = struct {
    /// The full form: any key type, any stateless `std.hash_map` context.
    pub fn Custom(comptime K: type, comptime Context: type) type {
        return struct {
            const Self = @This();

            const algebra = Algebra(Self);

            pub const Map = hash_map.HashMapUnmanaged(
                K,
                void,
                Context,
                hash_map.default_max_load_percentage,
            );
            /// The key type.
            pub const Key = K;
            /// What `add` and `unite` return when the allocator fails.
            pub const AddError = Allocator.Error;

            map: Map,

            /// The empty set. It holds no storage, and the first `add`
            /// allocates the initial table.
            pub const empty: Self = .{ .map = .empty };

            /// The empty set, under the name the bounded form uses.
            pub const init: Self = .{ .map = .empty };

            pub fn count(self: *const Self) usize {
                return self.map.count();
            }

            pub fn contains(self: *const Self, key: K) bool {
                return self.map.contains(key);
            }

            /// Add `key`. Returns true if `key` was newly added, false if
            /// already present, and `error.OutOfMemory` when the table has to
            /// grow and the allocator refuses. A key that is already present
            /// never allocates.
            pub fn add(self: *Self, gpa: Allocator, key: K) AddError!bool {
                const result = try self.map.getOrPut(gpa, key);
                return !result.found_existing;
            }

            /// Remove `key`. Returns false when absent. The slot is marked
            /// empty and no other key moves.
            pub fn remove(self: *Self, key: K) bool {
                return self.map.remove(key);
            }

            /// Drop every key and keep the table for reuse.
            pub fn clearRetainingCapacity(self: *Self) void {
                self.map.clearRetainingCapacity();
            }

            /// Release the table. The set is unusable until it is assigned a
            /// new value.
            pub fn deinit(self: *Self, gpa: Allocator) void {
                self.map.deinit(gpa);
            }

            /// A walk over the keys. The order follows the slots, so it is
            /// unspecified and it changes as the set grows.
            pub const KeyIterator = struct {
                inner: Map.KeyIterator,

                pub fn next(self: *KeyIterator) ?K {
                    const key = self.inner.next() orelse return null;
                    return key.*;
                }
            };

            pub fn keys(self: *const Self) KeyIterator {
                return .{ .inner = self.map.keyIterator() };
            }

            // --- The algebra, shared with `Custom` ---

            /// Remove every key this set does not share with `other`.
            pub fn intersect(self: *Self, other: *Self) void {
                algebra.intersect(self, other);
            }

            /// Add every key of `other`, spending `gpa`. Returns
            /// error.OutOfMemory when the table has to grow and the allocator
            /// refuses — the adds that fit are kept.
            pub fn unite(self: *Self, gpa: Allocator, other: *Self) AddError!void {
                return algebra.unite(self, gpa, other);
            }

            /// Remove every key of `other`. Returns nothing: absent keys are
            /// not an error.
            pub fn subtract(self: *Self, other: *Self) void {
                algebra.subtract(self, other);
            }

            /// Every key of `self` is in `other`.
            pub fn subsetOf(self: *Self, other: *Self) bool {
                return algebra.subsetOf(self, other);
            }

            /// Every key of `other` is in `self`.
            pub fn supersetOf(self: *Self, other: *Self) bool {
                return algebra.supersetOf(self, other);
            }

            /// No key appears in both.
            pub fn disjointWith(self: *Self, other: *Self) bool {
                return algebra.disjointWith(self, other);
            }

            // --- Storage the algebra reads ---

            const KeyWalk = KeyIterator;

            fn keyWalk(self: *Self) KeyWalk {
                return self.keys();
            }

            fn removeAll(self: *Self, walk: anytype) void {
                // A removal leaves the other slots in place, so the walk stays valid.
                while (walk.next()) |key| _ = self.remove(key);
            }

            /// This form allocates, so the algebra hands it the allocator.
            const allocates = true;
        };
    }

    pub fn Auto(comptime K: type) type {
        return Growing.Custom(K, hash_map.AutoContext(K));
    }

    pub const String = Growing.Custom([]const u8, hash_map.StringContext);
};

/// The set algebra, written once for both storage forms. `S` provides
/// `count`, `contains`, `removeAll`, `add`, `keyWalk`, `AddError`, and
/// `allocates`; nothing below reads the storage, so the bounded and growing
/// sets answer identically by construction.
fn Algebra(comptime S: type) type {
    return struct {
        const K = S.Key;

        pub const AddError = S.AddError;

        /// Insert one key through the form's own `add`. The growing form
        /// spends `gpa`; the bounded form has no allocator to spend, and its
        /// caller passes null.
        fn insert(self: *S, gpa: ?Allocator, key: K) AddError!void {
            if (comptime S.allocates) {
                _ = try self.add(gpa.?, key);
            } else {
                _ = try self.add(key);
            }
        }

        pub fn unite(self: *S, gpa: ?Allocator, other: *S) AddError!void {
            var walk = other.keyWalk();
            while (walk.next()) |key| try insert(self, gpa, key);
        }

        pub fn subtract(self: *S, other: *S) void {
            var walk = other.keyWalk();
            self.removeAll(&walk);
        }

        const Difference = struct {
            walk: S.KeyWalk,
            other: *S,

            pub fn next(diff: *Difference) ?K {
                while (diff.walk.next()) |key| {
                    if (!diff.other.contains(key)) return key;
                }
                return null;
            }
        };

        pub fn intersect(self: *S, other: *S) void {
            if (self == other) return;
            var diff: Difference = .{ .walk = self.keyWalk(), .other = other };
            self.removeAll(&diff);
        }

        pub fn subsetOf(self: *S, other: *S) bool {
            if (self.count() > other.count()) return false;
            var walk = self.keyWalk();
            while (walk.next()) |key| {
                if (!other.contains(key)) return false;
            }
            return true;
        }

        pub fn supersetOf(self: *S, other: *S) bool {
            return other.subsetOf(self);
        }

        pub fn disjointWith(self: *S, other: *S) bool {
            var walk = self.keyWalk();
            while (walk.next()) |key| {
                if (other.contains(key)) return false;
            }
            return true;
        }
    };
}

test "add, contains, remove, count" {
    var set: Auto(u32, 8) = .empty;
    try testing.expectEqual(@as(usize, 8), Auto(u32, 8).capacity);
    try testing.expect(set.addAssumeCapacity(1));
    try testing.expect(set.addAssumeCapacity(2));
    // duplicate: no count change
    try testing.expect(!set.addAssumeCapacity(1));
    try testing.expect(set.count() == 2);
    try testing.expect(set.contains(1));
    try testing.expect(!set.contains(3));
    try testing.expect(set.remove(1));
    try testing.expect(!set.contains(1));
    try testing.expect(!set.remove(1));
    try testing.expectEqual(@as(usize, 1), set.count());
}

test "intersect" {
    var a: Auto(u32, 8) = .empty;
    var b: Auto(u32, 8) = .empty;
    for ([_]u32{ 1, 2, 3, 4 }) |k| _ = try a.add(k);
    for ([_]u32{ 3, 4, 5 }) |k| _ = try b.add(k);

    a.intersect(&b);
    try testing.expectEqual(@as(usize, 2), a.count());
    try testing.expect(a.contains(3));
    try testing.expect(a.contains(4));
    try testing.expect(!a.contains(1));
    // other side untouched.
    try testing.expectEqual(@as(usize, 3), b.count());

    // Disjoint intersect empties.
    var c: Auto(u32, 8) = .empty;
    for ([_]u32{ 9, 10 }) |k| _ = try c.add(k);
    a.intersect(&c);
    try testing.expectEqual(@as(usize, 0), a.count());
}

test "subtract" {
    var a: Auto(u32, 8) = .empty;
    var b: Auto(u32, 8) = .empty;
    for ([_]u32{ 1, 2, 3, 4 }) |k| _ = try a.add(k);
    for ([_]u32{ 2, 4, 9 }) |k| _ = try b.add(k);

    a.subtract(&b);
    try testing.expectEqual(@as(usize, 2), a.count());
    try testing.expect(a.contains(1));
    try testing.expect(a.contains(3));
    // other side untouched.
    try testing.expect(b.contains(2));
}

test "bounded subtraction and intersection preserve order under collisions" {
    // The two sets disagree about equality. Subtraction probes self,
    // while intersection probes other. Every key starts in the last slot.
    const Context = struct {
        const Self = @This();
        mask: u8,

        pub fn hash(_: Self, _: u8) u32 {
            return 0xffff_ffff;
        }

        pub fn eql(ctx: Self, a: u8, b: u8) bool {
            return a & ctx.mask == b & ctx.mask;
        }
    };
    const Set = Custom(u8, Context, 8);
    var exact: Set = .initContext(.{ .mask = 0xff });
    var masked: Set = .initContext(.{ .mask = 7 });
    for ([_]u8{ 9, 4, 1, 10, 3, 0, 7, 8 }) |key| _ = try exact.add(key);
    for ([_]u8{ 2, 1, 5, 0 }) |key| _ = try masked.add(key);

    var difference = exact;
    difference.subtract(&masked);
    try testing.expectEqualSlices(u8, &.{ 9, 4, 10, 3, 7, 8 }, difference.keys());
    try testing.expect(!difference.contains(1));
    for (difference.keys()) |key| try testing.expect(difference.contains(key));

    var common = exact;
    common.intersect(&masked);
    try testing.expectEqualSlices(u8, &.{ 9, 1, 10, 0, 8 }, common.keys());
    try testing.expect(!common.contains(4));
    for (common.keys()) |key| try testing.expect(common.contains(key));
    try testing.expectEqualSlices(u8, &.{ 2, 1, 5, 0 }, masked.keys());

    // Several distinct keys in exact remove the same key from masked.
    masked.subtract(&exact);
    try testing.expectEqualSlices(u8, &.{5}, masked.keys());
    try testing.expect(masked.contains(13));
}

test "subsetOf, supersetOf, disjointWith" {
    var a: Auto(u32, 8) = .empty;
    var b: Auto(u32, 8) = .empty;
    for ([_]u32{ 1, 2, 3 }) |k| _ = try a.add(k);
    for ([_]u32{ 1, 2 }) |k| _ = try b.add(k);

    try testing.expect(b.subsetOf(&a));
    try testing.expect(!a.subsetOf(&b));
    try testing.expect(a.supersetOf(&b));
    try testing.expect(!a.disjointWith(&b));

    // Equal sets: subset both ways, not disjoint.
    var c: Auto(u32, 8) = .empty;
    for ([_]u32{ 1, 2 }) |k| _ = try c.add(k);
    try testing.expect(c.subsetOf(&b));
    try testing.expect(b.subsetOf(&c));
    try testing.expect(!b.disjointWith(&c));

    // Empty set: subset of everything, disjoint from everything.
    var d: Auto(u32, 8) = .empty;
    try testing.expect(d.subsetOf(&a));
    try testing.expect(d.disjointWith(&a));
}

test "unite at capacity" {
    var a: Auto(u32, 4) = .empty;
    var b: Auto(u32, 4) = .empty;
    for ([_]u32{ 1, 2 }) |k| _ = try a.add(k);
    for ([_]u32{ 3, 4, 5 }) |k| _ = try b.add(k);

    // Full union needs 5 slots; capacity 4. The 5th add is refused.
    try testing.expectError(error.NoSpaceLeft, a.unite(&b));
    try testing.expectEqual(@as(usize, 4), a.count());
    try testing.expect(a.contains(5) == false);
    // The adds that fit are kept.
    try testing.expect(a.contains(3));
    try testing.expect(a.contains(4));

    // uniteAssumeCapacity has room for the whole union.
    var full: Auto(u32, 8) = .empty;
    var other: Auto(u32, 8) = .empty;
    for ([_]u32{ 1, 2 }) |k| _ = full.addAssumeCapacity(k);
    for ([_]u32{ 3, 4 }) |k| _ = other.addAssumeCapacity(k);
    full.uniteAssumeCapacity(&other);
    try testing.expectEqual(@as(usize, 4), full.count());
}

test "String construction" {
    var set: String(4) = .empty;
    _ = try set.add("alpha");
    _ = try set.add("beta");
    try testing.expect(set.contains("alpha"));
    try testing.expect(!set.contains("gamma"));

    var other: String(4) = .empty;
    _ = try other.add("beta");
    _ = try other.add("gamma");

    set.intersect(&other);
    try testing.expectEqual(@as(usize, 1), set.count());
    try testing.expect(set.contains("beta"));
}

test "Growing: add, contains, remove, count" {
    var set: Growing.Auto(u32) = .empty;
    defer set.deinit(testing.allocator);

    try testing.expect(try set.add(testing.allocator, 1));
    try testing.expect(try set.add(testing.allocator, 2));
    // A key that is already present is not a second allocation.
    try testing.expect(!try set.add(testing.allocator, 1));
    try testing.expectEqual(@as(usize, 2), set.count());
    try testing.expect(set.contains(2));
    try testing.expect(!set.contains(3));
    try testing.expect(set.remove(1));
    try testing.expect(!set.remove(1));
    try testing.expectEqual(@as(usize, 1), set.count());

    set.clearRetainingCapacity();
    try testing.expectEqual(@as(usize, 0), set.count());
    try testing.expect(try set.add(testing.allocator, 7));
}

test "Growing: growth past the first table" {
    var set: Growing.Auto(u32) = .empty;
    defer set.deinit(testing.allocator);

    // Four times the initial table, so the table grows more than once.
    var key: u32 = 0;
    while (key < 256) : (key += 1) try testing.expect(try set.add(testing.allocator, key));
    try testing.expectEqual(@as(usize, 256), set.count());

    key = 0;
    while (key < 256) : (key += 1) try testing.expect(set.contains(key));

    var it = set.keys();
    var seen: usize = 0;
    while (it.next()) |_| seen += 1;
    try testing.expectEqual(@as(usize, 256), seen);
}

test "Growing: string keys" {
    var set: Growing.String = .empty;
    defer set.deinit(testing.allocator);

    _ = try set.add(testing.allocator, "alpha");
    _ = try set.add(testing.allocator, "beta");
    try testing.expect(set.contains("alpha"));
    try testing.expect(!set.contains("gamma"));

    var other: Growing.String = .empty;
    defer other.deinit(testing.allocator);
    _ = try other.add(testing.allocator, "beta");
    _ = try other.add(testing.allocator, "gamma");

    set.intersect(&other);
    try testing.expectEqual(@as(usize, 1), set.count());
    try testing.expect(set.contains("beta"));
    try testing.expect(!set.contains("alpha"));
}

test "Growing: unite spends the allocator" {
    var a: Growing.Auto(u32) = .empty;
    defer a.deinit(testing.allocator);
    var b: Growing.Auto(u32) = .empty;
    defer b.deinit(testing.allocator);

    for ([_]u32{ 1, 2 }) |key| _ = try a.add(testing.allocator, key);
    for ([_]u32{ 2, 3 }) |key| _ = try b.add(testing.allocator, key);

    try a.unite(testing.allocator, &b);
    try testing.expectEqual(@as(usize, 3), a.count());
    try testing.expect(a.contains(3));
    // other side untouched.
    try testing.expectEqual(@as(usize, 2), b.count());

    // The algebra answers the same as on the bounded form.
    var bounded_a: Auto(u32, 8) = .empty;
    var bounded_b: Auto(u32, 8) = .empty;
    for ([_]u32{ 1, 2 }) |key| _ = try bounded_a.add(key);
    for ([_]u32{ 2, 3 }) |key| _ = try bounded_b.add(key);
    try bounded_a.unite(&bounded_b);
    try testing.expect(!a.disjointWith(&b));
    try testing.expectEqual(bounded_a.disjointWith(&bounded_b), a.disjointWith(&b));
}

/// The key universe the agreement test draws from. Every intermediate set is
/// a subset of it, so membership can be compared key by key.
const agreement_keys = [_]u32{ 1, 2, 3, 4, 5, 6, 7, 8 };

/// Fill both forms with `keys`, asserting that each add reports the same
/// outcome.
fn fillBoth(
    bounded: *Auto(u32, 16),
    growing: *Growing.Auto(u32),
    keys: []const u32,
) !void {
    for (keys) |key| {
        try testing.expectEqual(
            try bounded.add(key),
            try growing.add(testing.allocator, key),
        );
    }
}

/// Assert that both forms hold the same keys: same count, same answers over
/// the universe, and the same keys once sorted, since the iteration orders
/// differ by design.
fn expectSameContents(bounded: *Auto(u32, 16), growing: *Growing.Auto(u32)) !void {
    try testing.expectEqual(@as(usize, bounded.count()), growing.count());
    for (agreement_keys) |key| {
        try testing.expectEqual(bounded.contains(key), growing.contains(key));
    }

    var bounded_keys: [16]u32 = undefined;
    const bounded_len = bounded.count();
    @memcpy(bounded_keys[0..bounded_len], bounded.keys());
    mem.sort(u32, bounded_keys[0..bounded_len], {}, sort.asc(u32));

    var growing_keys: [16]u32 = undefined;
    var len: usize = 0;
    var it = growing.keys();
    while (it.next()) |key| : (len += 1) growing_keys[len] = key;
    try testing.expectEqual(bounded_len, len);
    mem.sort(u32, growing_keys[0..len], {}, sort.asc(u32));

    try testing.expectEqualSlices(u32, bounded_keys[0..bounded_len], growing_keys[0..len]);
}

test "self-intersection and self-subtraction" {
    var bounded: Auto(u32, 16) = .empty;
    var growing: Growing.Auto(u32) = .empty;
    defer growing.deinit(testing.allocator);
    try fillBoth(&bounded, &growing, &agreement_keys);

    bounded.intersect(&bounded);
    growing.intersect(&growing);
    try testing.expectEqualSlices(u32, &agreement_keys, bounded.keys());
    try expectSameContents(&bounded, &growing);

    bounded.subtract(&bounded);
    growing.subtract(&growing);
    try testing.expectEqual(0, bounded.count());
    try expectSameContents(&bounded, &growing);
    try fillBoth(&bounded, &growing, &agreement_keys);
    try testing.expectEqualSlices(u32, &agreement_keys, bounded.keys());
    try expectSameContents(&bounded, &growing);
}

test "Growing and Custom answer identically" {
    const a_keys = [_]u32{ 1, 2, 3, 4 };
    const b_keys = [_]u32{ 3, 4, 5, 6 };

    var bounded_a: Auto(u32, 16) = .empty;
    var bounded_b: Auto(u32, 16) = .empty;
    var growing_a: Growing.Auto(u32) = .empty;
    defer growing_a.deinit(testing.allocator);
    var growing_b: Growing.Auto(u32) = .empty;
    defer growing_b.deinit(testing.allocator);

    try fillBoth(&bounded_a, &growing_a, &a_keys);
    try fillBoth(&bounded_b, &growing_b, &b_keys);
    try expectSameContents(&bounded_a, &growing_a);
    try expectSameContents(&bounded_b, &growing_b);

    // The predicates agree on every pair.
    try testing.expectEqual(bounded_a.subsetOf(&bounded_b), growing_a.subsetOf(&growing_b));
    try testing.expectEqual(bounded_a.supersetOf(&bounded_b), growing_a.supersetOf(&growing_b));
    try testing.expectEqual(bounded_a.disjointWith(&bounded_b), growing_a.disjointWith(&growing_b));

    // intersect keeps {3, 4} and leaves `b` alone.
    bounded_a.intersect(&bounded_b);
    growing_a.intersect(&growing_b);
    try expectSameContents(&bounded_a, &growing_a);
    try expectSameContents(&bounded_b, &growing_b);

    // subtract from the full pair: {1, 2}.
    try fillBoth(&bounded_a, &growing_a, &a_keys);
    bounded_a.subtract(&bounded_b);
    growing_a.subtract(&growing_b);
    try expectSameContents(&bounded_a, &growing_a);

    // unite back to {1, 2, 3, 4, 5, 6}.
    try bounded_a.unite(&bounded_b);
    try growing_a.unite(testing.allocator, &growing_b);
    try expectSameContents(&bounded_a, &growing_a);

    // remove one key from each, then the empty-set predicates.
    try testing.expectEqual(bounded_a.remove(3), growing_a.remove(3));
    try expectSameContents(&bounded_a, &growing_a);

    var bounded_empty: Auto(u32, 16) = .empty;
    var growing_empty: Growing.Auto(u32) = .empty;
    defer growing_empty.deinit(testing.allocator);
    try testing.expectEqual(
        bounded_empty.subsetOf(&bounded_a),
        growing_empty.subsetOf(&growing_a),
    );
    try testing.expectEqual(
        bounded_empty.disjointWith(&bounded_a),
        growing_empty.disjointWith(&growing_a),
    );
}
