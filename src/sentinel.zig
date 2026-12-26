//! An optional value packed into the value's own representation.
//!
//! `Optional(T, sentinel)` stores the absent state as `sentinel` in the `raw`
//! field, so the type keeps `T`'s size and alignment where Zig's `?T` adds a
//! tag and padding. The caller picks a value the program never needs to
//! store, such as `-1` for a file descriptor or `maxInt(u32)` for an id.

const std = @import("std");
const assert = std.debug.assert;
const math = std.math;
const meta = std.meta;
const testing = std.testing;

/// An optional `T` whose absent value is `sentinel`, with the same size and
/// alignment as `T`.
///
/// `sentinel` must be a value the program never needs to store, because
/// `get` reports it as null. A zero-sized `T` is a compile error, and so is
/// an untagged union, which has no equality to compare against the sentinel.
pub fn Optional(comptime T: type, comptime sentinel: T) type {
    return struct {
        const Self = @This();

        // A one-word encoding passes in a register; a larger T is read
        // through a pointer to avoid a copy.
        const Receiver = if (@sizeOf(Self) > @sizeOf(usize)) *const Self else Self;

        comptime {
            if (@sizeOf(T) == 0) @compileError(
                "sentinel.Optional: " ++ @typeName(T) ++ " has no spare value; " ++
                    "a zero-sized type cannot carry an absent value",
            );
            if (@sizeOf(Self) != @sizeOf(T)) @compileError(
                "sentinel.Optional: " ++ @typeName(T) ++ " changes size in the wrapper",
            );
            if (@alignOf(Self) != @alignOf(T)) @compileError(
                "sentinel.Optional: " ++ @typeName(T) ++ " changes alignment in the wrapper",
            );
        }

        /// The encoded value: `sentinel` for `.none`, otherwise the stored
        /// value. Writing the sentinel here makes `get` return null.
        raw: T,

        /// The absent value: `raw` holds the sentinel.
        pub const none: Self = .{ .raw = sentinel };

        /// Store an optional value; `null` becomes `.none`.
        ///
        /// A present value equal to the sentinel is a programming error.
        /// Debug and safe builds assert. Fast builds store it, and `get`
        /// reports it as null.
        pub fn init(value: ?T) Self {
            const present = value orelse return .none;
            assert(!same(T, present, sentinel));
            return .{ .raw = present };
        }

        /// The stored value, or null for `.none`.
        pub inline fn get(self: Receiver) ?T {
            if (same(T, self.raw, sentinel)) return null;
            return self.raw;
        }
    };
}

/// Whether two values encode the same `T`: field-wise for aggregates and
/// bit-for-bit for floats, so a NaN sentinel matches itself.
fn same(comptime T: type, a: T, b: T) bool {
    switch (@typeInfo(T)) {
        .float => {
            const Bits = @Int(.unsigned, @bitSizeOf(T));
            return @as(Bits, @bitCast(a)) == @as(Bits, @bitCast(b));
        },
        .array => |info| {
            for (a, b) |x, y| {
                if (!same(info.child, x, y)) return false;
            }
            return true;
        },
        .vector => |info| {
            inline for (0..info.len) |i| {
                if (!same(info.child, a[i], b[i])) return false;
            }
            return true;
        },
        .@"struct" => |info| {
            if (info.layout == .@"packed") return a == b;
            inline for (info.field_names) |name| {
                if (!same(@TypeOf(@field(a, name)), @field(a, name), @field(b, name))) {
                    return false;
                }
            }
            return true;
        },
        .@"union" => |info| {
            if (info.layout == .@"packed") return a == b;
            if (info.tag_type == null) @compileError(
                "sentinel.Optional: cannot compare untagged union " ++ @typeName(T),
            );
            if (meta.activeTag(a) != meta.activeTag(b)) return false;
            return switch (a) {
                inline else => |value, tag| same(@TypeOf(value), value, @field(b, @tagName(tag))),
            };
        },
        else => return meta.eql(a, b),
    }
}

test Optional {
    const Fd = Optional(i32, -1);
    try testing.expectEqual(@as(usize, 4), @sizeOf(Fd));
    try testing.expectEqual(@as(usize, 4), @alignOf(Fd));
    try testing.expectEqual(@as(?i32, null), Fd.none.get());
    try testing.expectEqual(@as(?i32, 0), Fd.init(0).get());
    try testing.expectEqual(@as(?i32, 3), Fd.init(3).get());
    try testing.expectEqual(@as(?i32, math.maxInt(i32)), Fd.init(math.maxInt(i32)).get());

    const Id = Optional(u32, math.maxInt(u32));
    try testing.expectEqual(@as(?u32, null), Id.none.get());
    try testing.expectEqual(@as(?u32, 7), Id.init(7).get());
    try testing.expectEqual(@as(?u32, null), Id.init(null).get());
    const below: Id = .init(math.maxInt(u32) - 1);
    try testing.expectEqual(@as(?u32, math.maxInt(u32) - 1), below.get());
}

test "the raw sentinel reads as none" {
    const Id = Optional(u32, 0);
    const absent: Id = .{ .raw = 0 };
    try testing.expectEqual(@as(?u32, null), absent.get());
    try testing.expectEqual(@as(?u32, null), Id.none.get());
    const present: Id = .{ .raw = 1 };
    try testing.expectEqual(@as(?u32, 1), present.get());
}

test "a NaN sentinel matches itself" {
    const F = Optional(f64, math.nan(f64));
    try testing.expectEqual(@as(?f64, null), F.none.get());
    try testing.expectEqual(@as(?f64, 1.5), F.init(1.5).get());
    try testing.expectEqual(@as(?f64, 0.0), F.init(0.0).get());
    try testing.expectEqual(@as(?f64, null), F.init(null).get());
}

test "composite sentinels compare field-wise" {
    const Padded = struct { a: u8, b: u32 };
    const P = Optional(Padded, .{ .a = 0, .b = 0 });
    try testing.expectEqual(@as(usize, @sizeOf(Padded)), @sizeOf(P));
    try testing.expectEqual(@as(usize, @alignOf(Padded)), @alignOf(P));
    try testing.expectEqual(@as(?Padded, null), P.none.get());
    const p: P = .init(.{ .a = 1, .b = 2 });
    try testing.expectEqual(@as(?Padded, .{ .a = 1, .b = 2 }), p.get());

    const Inner = struct { tag: u8, value: f64 };
    const I = Optional(Inner, .{ .tag = 0, .value = math.nan(f64) });
    try testing.expectEqual(@as(?Inner, null), I.none.get());
    try testing.expectEqual(@as(u8, 9), I.init(.{ .tag = 9, .value = 2.5 }).get().?.tag);

    const E = enum { idle, busy };
    const S = Optional(E, .idle);
    try testing.expectEqual(@as(?E, null), S.none.get());
    try testing.expectEqual(@as(?E, .busy), S.init(.busy).get());

    const A = Optional([3]u8, .{ 0, 0, 0 });
    try testing.expectEqual(@as(usize, 3), @sizeOf(A));
    try testing.expectEqual(@as(?[3]u8, null), A.none.get());
    try testing.expectEqual(@as(u8, 2), A.init(.{ 1, 2, 3 }).get().?[1]);

    const V = Optional(@Vector(2, u8), @as(@Vector(2, u8), @splat(255)));
    try testing.expectEqual(@as(?@Vector(2, u8), null), V.none.get());
    try testing.expectEqual(@as(u8, 2), V.init(.{ 1, 2 }).get().?[1]);

    const U = Optional(union(enum) { a: u8, b: f64 }, .{ .b = 0 });
    try testing.expect(U.none.get() == null);
    const u: U = .init(.{ .a = 3 });
    try testing.expectEqual(@as(u8, 3), u.get().?.a);
}

test "a value larger than a word reads through a pointer" {
    const Big = struct { a: u64, b: u64 };
    const B = Optional(Big, .{ .a = 0, .b = 0 });
    try testing.expectEqual(@as(usize, 16), @sizeOf(B));
    const b: B = .init(.{ .a = 7, .b = 8 });
    try testing.expectEqual(@as(?Big, .{ .a = 7, .b = 8 }), b.get());
    try testing.expectEqual(@as(?Big, null), B.none.get());
}
