//! Constant-time operations over secret integers.
//!
//! `std.crypto.timing_safe.eql` answers a `bool`, and a `bool` is one
//! `@intFromBool` away from a branch. This module answers a mask instead: all
//! ones when the condition holds, zero when it does not. A mask composes with
//! bitwise operators, `select`, and `swap` without a branch, and the only way
//! back to a `bool` is `declassify`.
//!
//! A mask is a plain integer of the operand type, not a newtype. Zig has no
//! operator overloading, so a wrapper would put `a.andWith(b).select(x, y)`
//! in every loop. The cost of the plain integer is that the type system does
//! not stop a caller from branching on one, so every `declassify` call is the
//! grep point for a review.
//!
//! This is the mask-first layer above `std.crypto.timing_safe`. A predicate
//! answers a mask and `select` takes it directly. `valueBarrier` is always
//! applied: there is no mitigation level to turn off, because the fast path
//! is silent. `docs/slop/ct.md` has the comparison with std's surface.
//!
//! Out of scope: cache timing, speculation, instructions whose latency
//! depends on an operand value, and division or modulo on secrets. `lookup`
//! reads the whole table, so it only defends a table that fits in one or two
//! cache lines.

const std = @import("std");
const crypto = std.crypto;
const assert = std.debug.assert;
const math = std.math;
const mem = std.mem;
const testing = std.testing;
const builtin = @import("builtin");

const memx = @import("mem.zig");

/// The mask type for `T`: an integer for an integer, and the element type for
/// an array, a slice, or a pointer to an array. All ones is true, zero false.
pub fn Mask(comptime T: type) type {
    return switch (@typeInfo(T)) {
        .int => T,
        .array => |info| {
            if (@typeInfo(info.child) != .int) {
                @compileError("ct compares integers, not " ++ @typeName(info.child));
            }
            return info.child;
        },
        .pointer => |info| switch (info.size) {
            .slice => {
                if (@typeInfo(info.child) != .int) {
                    @compileError("ct compares integers, not " ++ @typeName(info.child));
                }
                return info.child;
            },
            .one => {
                if (@typeInfo(info.child) != .array) {
                    @compileError("ct takes a pointer to an array, found " ++ @typeName(T));
                }
                return Mask(info.child);
            },
            else => @compileError("ct takes a slice or a pointer to an array, found " ++
                @typeName(T)),
        },
        else => @compileError("ct takes an integer, an array, or a slice, found " ++
            @typeName(T)),
    };
}

fn length(x: anytype) usize {
    return switch (@typeInfo(@TypeOf(x))) {
        .array => |info| info.len,
        .pointer => |info| switch (info.size) {
            .slice => x.len,
            .one => length(x.*),
            else => unreachable,
        },
        .int => 1,
        else => unreachable,
    };
}

fn at(x: anytype, i: usize) Mask(@TypeOf(x)) {
    return switch (@typeInfo(@TypeOf(x))) {
        .array => x[i],
        .pointer => |info| switch (info.size) {
            .slice, .one => x[i],
            else => unreachable,
        },
        .int => x,
        else => unreachable,
    };
}

fn isSequence(comptime T: type) bool {
    return @typeInfo(T) != .int;
}

/// The const form of a sequence type, so the second operand can differ in
/// mutability without changing the element type.
fn Const(comptime T: type) type {
    return switch (@typeInfo(T)) {
        .pointer => |info| switch (info.size) {
            .slice => []const info.child,
            .one => *const info.child,
            else => T,
        },
        else => T,
    };
}

fn allOnes(comptime T: type) T {
    return ~@as(T, 0);
}

/// All ones when `x` is zero, zero otherwise.
fn isZeroInt(x: anytype) @TypeOf(x) {
    const T = @TypeOf(x);
    const bits = @bitSizeOf(T);
    comptime assert(bits > 0);
    const U = @Int(.unsigned, bits);
    const ux: U = @bitCast(x);
    const nonzero = (ux | (0 -% ux)) >> (bits - 1);
    return @bitCast(nonzero -% 1);
}

/// All ones when `a` is less than `b`, zero otherwise. Signed types compare
/// as signed, unsigned as unsigned.
fn lessThanInt(a: anytype, b: @TypeOf(a)) @TypeOf(a) {
    const T = @TypeOf(a);
    const bits = @bitSizeOf(T);
    comptime assert(bits > 0);

    // Unsigned order is already the bit order. A signed value needs its sign
    // bit flipped first, so the unsigned comparison of the biased values is
    // the signed comparison of the originals. The borrow of an unsigned
    // subtraction is the comparison, with no branch in the emitted code.
    const U = @Int(.unsigned, bits);
    const bias: U = switch (@typeInfo(T).int.signedness) {
        .unsigned => 0,
        .signed => @as(U, 1) << (bits - 1),
    };
    const ua: U = @as(U, @bitCast(a)) ^ bias;
    const ub: U = @as(U, @bitCast(b)) ^ bias;
    const diff = @subWithOverflow(ua, ub);
    return @bitCast(@as(U, 0) -% @as(U, diff[1]));
}

/// All ones when `a` equals `b`, zero otherwise.
///
/// Two slices compare only when their lengths are equal. Length is public, and
/// a length mismatch returns zero without reading either buffer.
pub fn eq(a: anytype, b: Const(@TypeOf(a))) Mask(@TypeOf(a)) {
    const T = @TypeOf(a);
    if (comptime !isSequence(T)) return isZeroInt(a ^ b);

    const E = Mask(T);
    if (length(a) != length(b)) return 0;
    var acc: E = 0;
    var i: usize = 0;
    while (i < length(a)) : (i += 1) acc |= at(a, i) ^ at(b, i);
    return isZeroInt(acc);
}

/// All ones when `a` is not equal to `b`, zero otherwise.
pub fn ne(a: anytype, b: Const(@TypeOf(a))) Mask(@TypeOf(a)) {
    return ~eq(a, b);
}

/// All ones when `a` is less than `b`, zero otherwise.
///
/// Integers compare by value. Arrays and slices compare lexicographically over
/// their elements, as `std.mem.order` does: the first difference decides, and
/// a shorter equal prefix is less. Two slices may differ in length.
pub fn lt(a: anytype, b: Const(@TypeOf(a))) Mask(@TypeOf(a)) {
    const T = @TypeOf(a);
    if (comptime !isSequence(T)) return lessThanInt(a, b);

    const E = Mask(T);
    const common = @min(length(a), length(b));
    var less: E = 0;
    var same: E = allOnes(E);
    var i: usize = 0;
    while (i < common) : (i += 1) {
        less |= lessThanInt(at(a, i), at(b, i)) & same;
        same &= isZeroInt(at(a, i) ^ at(b, i));
    }
    if (length(a) < length(b)) less |= same;
    return less;
}

/// All ones when `a` is greater than `b`, zero otherwise.
///
/// The comparison is the mirror of `lt`: integers by value, arrays and slices
/// lexicographically, and a longer equal prefix is greater.
pub fn gt(a: anytype, b: Const(@TypeOf(a))) Mask(@TypeOf(a)) {
    return lt(b, a);
}

/// All ones when `a` is less than or equal to `b`, zero otherwise.
pub fn le(a: anytype, b: Const(@TypeOf(a))) Mask(@TypeOf(a)) {
    return ~lt(b, a);
}

/// All ones when `a` is greater than or equal to `b`, zero otherwise.
pub fn ge(a: anytype, b: Const(@TypeOf(a))) Mask(@TypeOf(a)) {
    return ~lt(a, b);
}

/// All ones when every element of `a` is zero, zero otherwise.
pub fn isZero(a: anytype) Mask(@TypeOf(a)) {
    const T = @TypeOf(a);
    if (comptime !isSequence(T)) return isZeroInt(a);

    const E = Mask(T);
    var acc: E = 0;
    var i: usize = 0;
    while (i < length(a)) : (i += 1) acc |= at(a, i);
    return isZeroInt(acc);
}

/// All ones when any element of `a` is nonzero, zero otherwise.
pub fn isNonZero(a: anytype) Mask(@TypeOf(a)) {
    return ~isZero(a);
}

/// All ones when `c` is true, zero otherwise.
///
/// This widens a `bool` into a mask of `T`: a carry out of an addition, a
/// borrow, or a predicate that arrived as a `bool`. The bit crosses
/// `valueBarrier`, so the comparison that built `c` cannot fold into a branch.
pub fn mask(comptime T: type, c: bool) T {
    comptime {
        if (@typeInfo(T) != .int) {
            @compileError("ct.mask takes an integer type, found " ++ @typeName(T));
        }
        if (@bitSizeOf(T) == 0) {
            @compileError("ct.mask needs a type with at least one bit");
        }
    }
    const bit: usize = if (is_wasm) valueBarrier(@intFromBool(c)) else @intFromBool(c);
    return valueBarrier(maskFromUsize(T, 0 -% bit));
}

/// All ones when the top bit of `x` is set, zero otherwise.
///
/// A signed `x` answers all ones when it is negative. An unsigned `x` answers
/// all ones when its most significant bit is set. The arithmetic shift crosses
/// `valueBarrier`: a raw shift of a secret can lower to a branch on the sign
/// bit, which is why this is not five characters at the call site.
pub fn signMask(x: anytype) @TypeOf(x) {
    const T = @TypeOf(x);
    comptime {
        if (@typeInfo(T) != .int) {
            @compileError("ct.signMask takes an integer, found " ++ @typeName(T));
        }
        if (@bitSizeOf(T) == 0) {
            @compileError("ct.signMask needs a type with at least one bit");
        }
    }
    const bits = @bitSizeOf(T);
    const S = @Int(.signed, bits);
    const s: S = @bitCast(x);
    return valueBarrier(@as(T, @bitCast(s >> (bits - 1))));
}

/// An integer, or a vector whose element is an integer.
fn isIntOrVector(comptime T: type) bool {
    return switch (@typeInfo(T)) {
        .int => true,
        .vector => |info| @typeInfo(info.child) == .int,
        else => false,
    };
}

/// Choose `a` when `mask` is all ones and `b` when it is zero.
///
/// The mask and both values have one type: an integer, or a vector of integers
/// for the lanes of a SIMD loop. The result is bitwise, not a conditional
/// move: build the mask, pass it through `valueBarrier` if the compiler can
/// see how it was built, then select with it.
pub inline fn select(m: anytype, a: @TypeOf(m), b: @TypeOf(m)) @TypeOf(m) {
    const T = @TypeOf(m);
    if (comptime !isIntOrVector(T)) {
        @compileError("ct.select takes an integer or a vector of integers, found " ++
            @typeName(T));
    }
    return (a & m) | (b & ~m);
}

/// Exchange `a` and `b` when `mask` is all ones, and leave them alone when it
/// is zero. The mask is an integer, or a vector of integers with one mask lane
/// per value lane.
pub inline fn swap(m: anytype, a: *@TypeOf(m), b: *@TypeOf(m)) void {
    const T = @TypeOf(m);
    if (comptime !isIntOrVector(T)) {
        @compileError("ct.swap takes an integer or a vector of integers, found " ++
            @typeName(T));
    }
    const t = (a.* ^ b.*) & m;
    a.* ^= t;
    b.* ^= t;
}

/// Write `a` when `mask` is 0xff and `b` when it is zero, one byte at a time.
///
/// The write is bitwise, so any other mask blends the two bytes. `out` has the
/// same length as both inputs, and may be one of them.
pub fn selectBytes(m: u8, out: []u8, a: []const u8, b: []const u8) void {
    assert(out.len == a.len);
    assert(a.len == b.len);
    var i: usize = 0;
    while (i < out.len) : (i += 1) {
        out[i] = (a[i] & m) | (b[i] & ~m);
    }
}

/// Read `table[index]` in time that does not depend on `index`.
///
/// Every entry is read and masked by whether its position is `index`, so the
/// cost is the table length whatever the index. An index outside the table
/// returns zero. The table length is public, and the index may be secret.
///
/// The loop touches every cache line in the table. Use it for a table that
/// fits in one or two cache lines, such as an S-box or an alphabet.
pub fn lookup(table: anytype, index: usize) Mask(@TypeOf(table)) {
    const T = Mask(@TypeOf(table));
    comptime {
        if (@typeInfo(T) != .int) {
            @compileError("ct.lookup takes an integer table, found " ++ @typeName(T));
        }
        if (@bitSizeOf(T) == 0) {
            @compileError("ct.lookup needs an element type with at least one bit");
        }
    }

    var out: T = 0;
    var i: usize = 0;
    while (i < length(table)) : (i += 1) {
        out |= at(table, i) & maskFromUsize(T, isZeroInt(i ^ index));
    }
    return out;
}

/// Widen a `usize` mask to `T`: truncate when `T` is narrower, sign-extend
/// when it is wider, so all ones stays all ones and zero stays zero.
fn maskFromUsize(comptime T: type, m: usize) T {
    const bits = @bitSizeOf(T);
    if (bits <= @bitSizeOf(usize)) {
        const U = @Int(.unsigned, bits);
        return @bitCast(@as(U, @truncate(m)));
    }
    const Signed = @Int(.signed, bits);
    const wide: Signed = @as(isize, @bitCast(m));
    return @bitCast(wide);
}

/// Return `x` through a register, so the compiler cannot fold the expression
/// that built it across this call.
///
/// A mask built from a comparison and consumed by `select` is otherwise one
/// pattern the backend may recognize and lower as a conditional move. That
/// lowering is constant time, but it depends on a pass scheduler this module
/// does not control, so the barrier keeps the select bitwise. The cost is the
/// register round trip.
///
/// The body follows `std.crypto.timing_safe.valueBarrier`: a value wider than
/// a machine word is split into words, so a `u128` stays in registers. A
/// vector takes the same path: its bits are one unsigned integer of the vector
/// width, which crosses the barrier and is bitcast back. A target without
/// general-purpose registers has no register to name; SPIR-V returns the value
/// unchanged, and wasm uses the register form, which spills to memory.
pub fn valueBarrier(x: anytype) @TypeOf(x) {
    const T = @TypeOf(x);
    comptime {
        if (!isIntOrVector(T)) {
            @compileError("ct.valueBarrier takes an integer or a vector of integers, found " ++
                @typeName(T));
        }
    }
    if (@inComptime()) return x;
    if (comptime @typeInfo(T) == .vector) {
        const U = @Int(.unsigned, @bitSizeOf(T));
        return @bitCast(valueBarrier(@as(U, @bitCast(x))));
    }

    const bits = @bitSizeOf(T);
    if (bits == 0) return x;
    if (builtin.cpu.arch.isSpirV()) return x;

    const U = @Int(.unsigned, bits);
    const u: U = @bitCast(x);
    const register_bits = if (is_wasm) 64 else @bitSizeOf(usize);
    if (bits > register_bits) {
        var r: U = 0;
        inline for (0..@divCeil(bits, register_bits)) |i| {
            const shift = i * register_bits;
            const w: @Int(.unsigned, register_bits) = @truncate(u >> shift);
            r |= @as(U, valueBarrier(w)) << shift;
        }
        return @bitCast(r);
    }

    const R = @Int(.unsigned, math.ceilPowerOfTwoAssert(u16, @max(bits, 8)));
    const w: R = u;
    const hidden = if (builtin.zig_backend == .stage2_c and builtin.abi == .msvc) msvc: {
        const optblocker = struct {
            var zero: R = 0;
            var ptr: *volatile R = &zero;
        };
        break :msvc w ^ optblocker.ptr.*;
    } else asm (""
        : [ret] "=r" (-> R),
        : [x] "0" (w),
    );
    return @bitCast(@as(U, @truncate(hidden)));
}

const is_wasm = builtin.cpu.arch == .wasm32 or builtin.cpu.arch == .wasm64;

/// Mark memory as secret for Valgrind. A conditional jump or a load whose
/// address depends on the marked bytes is reported as an uninitialized read.
///
/// This forwards `std.crypto.timing_safe.classify`, so a caller that already
/// imports this module does not need a second import for the taint half.
pub fn classify(ptr: anytype) void {
    crypto.timing_safe.classify(ptr);
}

/// Mark memory as public again after `classify`.
///
/// The only branch on a mask or on secret bytes belongs after this call.
pub fn declassify(ptr: anytype) void {
    crypto.timing_safe.declassify(ptr);
}

/// Return `x` after marking it public.
///
/// `declassify` takes a pointer because the Valgrind request works on memory.
/// This is the same request for a value a rejection boundary wants to return:
/// the value crosses memory, so the request covers it, and the result is
/// public. The `!= 0` on a returned mask is still the one branch, and this
/// call is still the grep point.
pub fn declassifyValue(x: anytype) @TypeOf(x) {
    const T = @TypeOf(x);
    comptime {
        const info = @typeInfo(T);
        if (info != .int and info != .bool) {
            @compileError("ct.declassifyValue takes an integer or a bool, found " ++
                @typeName(T));
        }
    }
    if (@inComptime()) return x;

    var v = x;
    declassify(&v);
    const slot: *volatile T = &v;
    return slot.*;
}

fn expectMask(comptime T: type, condition: bool, got: T) !void {
    const expected: T = if (condition) allOnes(T) else 0;
    try testing.expectEqual(expected, got);
}

test eq {
    inline for (.{ u1, u2, u8, u16, u32, u64, u128, usize }) |T| {
        for ([_]T{ 0, 1, math.maxInt(T) }) |value| {
            try expectMask(T, true, eq(value, value));
            if (value != 0) try expectMask(T, false, eq(value, 0));
        }
        try expectMask(T, false, eq(@as(T, 0), 1));
        try expectMask(T, true, eq(@as(T, 0), 0));
    }
    inline for (.{ i8, i16, i32, i64, i128, isize }) |T| {
        for ([_]T{ math.minInt(T), -1, 0, 1, math.maxInt(T) }) |value| {
            try expectMask(T, true, eq(value, value));
            try expectMask(T, false, eq(value, value +% 1));
        }
    }
}

test ne {
    try expectMask(u8, false, ne(@as(u8, 7), 7));
    try expectMask(u8, true, ne(@as(u8, 7), 8));
    try expectMask(i32, true, ne(@as(i32, -1), 1));
}

test isZero {
    try expectMask(u8, true, isZero(@as(u8, 0)));
    try expectMask(u8, false, isZero(@as(u8, 1)));
    try expectMask(u8, false, isZero(@as(u8, math.maxInt(u8))));
    try expectMask(i16, true, isZero(@as(i16, 0)));
    try expectMask(i16, false, isZero(@as(i16, -1)));
}

test isNonZero {
    try expectMask(u32, false, isNonZero(@as(u32, 0)));
    try expectMask(u32, true, isNonZero(@as(u32, 9)));
}

test mask {
    inline for (.{ u1, u2, u8, u16, u32, u64, u128, usize }) |T| {
        try expectMask(T, true, mask(T, true));
        try expectMask(T, false, mask(T, false));
    }
    inline for (.{ i8, i16, i32, i64, i128, isize }) |T| {
        try expectMask(T, true, mask(T, true));
        try expectMask(T, false, mask(T, false));
    }
}

test signMask {
    inline for (.{ u8, u16, u32, u64, u128 }) |T| {
        const top = @as(T, 1) << (@bitSizeOf(T) - 1);
        try expectMask(T, true, signMask(top));
        try expectMask(T, false, signMask(top - 1));
        try expectMask(T, false, signMask(@as(T, 0)));
    }
    inline for (.{ i8, i16, i32, i64, i128 }) |T| {
        try expectMask(T, true, signMask(@as(T, -1)));
        try expectMask(T, true, signMask(@as(T, math.minInt(T))));
        try expectMask(T, false, signMask(@as(T, 0)));
        try expectMask(T, false, signMask(@as(T, math.maxInt(T))));
    }
    try expectMask(u1, true, signMask(@as(u1, 1)));
    try expectMask(u1, false, signMask(@as(u1, 0)));
}

test lt {
    inline for (.{ u1, u2, u8, u16, u32, u64, u128, usize }) |T| {
        const values = [_]T{
            @truncate(0),
            @truncate(1),
            @truncate(2),
            @truncate(math.maxInt(T) / 2),
            @truncate(math.maxInt(T) - 1),
            math.maxInt(T),
        };
        for (values) |a| {
            for (values) |b| {
                try expectMask(T, a < b, lt(a, b));
            }
        }
    }
    inline for (.{ i8, i16, i32, i64, isize }) |T| {
        const values = [_]T{ math.minInt(T), -2, -1, 0, 1, 2, math.maxInt(T) };
        for (values) |a| {
            for (values) |b| {
                try expectMask(T, a < b, lt(a, b));
            }
        }
    }
}

test "gt, le, and ge" {
    inline for (.{ u1, u2, u8, u16, u32, u64, u128, usize }) |T| {
        const values = [_]T{
            @truncate(0),
            @truncate(1),
            @truncate(2),
            @truncate(math.maxInt(T) / 2),
            @truncate(math.maxInt(T) - 1),
            math.maxInt(T),
        };
        for (values) |a| {
            for (values) |b| {
                try expectMask(T, a > b, gt(a, b));
                try expectMask(T, a <= b, le(a, b));
                try expectMask(T, a >= b, ge(a, b));
            }
        }
    }
    inline for (.{ i8, i16, i32, i64, isize }) |T| {
        const values = [_]T{ math.minInt(T), -2, -1, 0, 1, 2, math.maxInt(T) };
        for (values) |a| {
            for (values) |b| {
                try expectMask(T, a > b, gt(a, b));
                try expectMask(T, a <= b, le(a, b));
                try expectMask(T, a >= b, ge(a, b));
            }
        }
    }
}

test "eq over arrays and slices" {
    var a: [32]u8 = @splat(7);
    a[0] = 0xab;
    a[1] = 1;
    a[2] = 2;
    a[3] = 3;
    const b = a;
    const b_slice: []const u8 = &b;
    try expectMask(u8, true, eq(a, b));
    try expectMask(u8, true, eq(&a, &a));

    var c = a;
    c[31] = 8;
    try expectMask(u8, false, eq(&a, &c));
    try expectMask(u8, true, ne(&a, &c));

    const slice: []const u8 = &a;
    try expectMask(u8, true, eq(slice, b_slice));
    try expectMask(u8, false, eq(slice, slice[1..]));

    // The second operand may be the mutable one, and a mutable slice may
    // compare with a const one.
    try expectMask(u8, true, eq(&b, &a));
    var mutable = [_]u8{ 1, 2, 3, 4 };
    const mutable_slice: []u8 = &mutable;
    const const_slice: []const u8 = &mutable;
    try expectMask(u8, true, eq(mutable_slice, const_slice));
    try expectMask(u8, false, lt(mutable_slice, const_slice));
}

test "lt over arrays and slices" {
    const a = [_]u8{ 1, 2, 3 };
    const b = [_]u8{ 1, 2, 4 };
    const c = [_]u8{ 1, 2 };
    const a_slice: []const u8 = &a;
    const b_slice: []const u8 = &b;
    const c_slice: []const u8 = &c;
    try expectMask(u8, true, lt(&a, &b));
    try expectMask(u8, false, lt(&b, &a));
    try expectMask(u8, true, lt(c_slice, a_slice));
    try expectMask(u8, false, lt(a_slice, c_slice));
    try expectMask(u8, false, lt(&a, &a));
    try expectMask(u8, true, lt(a_slice, b_slice));
}

test "gt, le, and ge over arrays and slices" {
    const a = [_]u8{ 1, 2, 3 };
    const b = [_]u8{ 1, 2, 4 };
    const c = [_]u8{ 1, 2 };
    const a_slice: []const u8 = &a;
    const b_slice: []const u8 = &b;
    const c_slice: []const u8 = &c;

    try expectMask(u8, false, gt(&a, &b));
    try expectMask(u8, true, gt(&b, &a));
    try expectMask(u8, true, gt(a_slice, c_slice));
    try expectMask(u8, true, gt(b_slice, a_slice));

    try expectMask(u8, true, le(&a, &b));
    try expectMask(u8, true, le(&a, &a));
    try expectMask(u8, false, le(&b, &a));
    try expectMask(u8, true, le(c_slice, a_slice));

    try expectMask(u8, true, ge(&a, &a));
    try expectMask(u8, true, ge(&b, &a));
    try expectMask(u8, false, ge(&a, &b));
    try expectMask(u8, true, ge(a_slice, c_slice));
    try expectMask(u8, true, ge(b_slice, a_slice));
}

test "isZero over arrays and slices" {
    const zeroes = [_]u8{ 0, 0, 0 };
    const one = [_]u8{ 0, 1, 0 };
    try expectMask(u8, true, isZero(&zeroes));
    try expectMask(u8, false, isNonZero(&zeroes));
    try expectMask(u8, false, isZero(&one));
    try expectMask(u8, true, isNonZero(&one));
}

test select {
    try testing.expectEqual(@as(u8, 0xab), select(@as(u8, 0xff), 0xab, 0xcd));
    try testing.expectEqual(@as(u8, 0xcd), select(@as(u8, 0x00), 0xab, 0xcd));
    try testing.expectEqual(@as(i32, -7), select(@as(i32, -1), -7, 9));
    try testing.expectEqual(@as(i32, 9), select(@as(i32, 0), -7, 9));
    try testing.expectEqual(
        @as(u64, 0x0123456789abcdef),
        select(allOnes(u64), 0x0123456789abcdef, 0xfedcba9876543210),
    );
}

test swap {
    var a: u32 = 0x11111111;
    var b: u32 = 0x22222222;
    swap(allOnes(u32), &a, &b);
    try testing.expectEqual(@as(u32, 0x22222222), a);
    try testing.expectEqual(@as(u32, 0x11111111), b);
    swap(@as(u32, 0), &a, &b);
    try testing.expectEqual(@as(u32, 0x22222222), a);
    try testing.expectEqual(@as(u32, 0x11111111), b);
}

test "select and swap over vectors" {
    const V = @Vector(8, u16);
    const yes: V = @splat(0x1111);
    const no: V = @splat(0x2222);
    const all: V = @splat(allOnes(u16));
    const none: V = @splat(0);
    const lanes: V = .{ allOnes(u16), 0, allOnes(u16), 0, allOnes(u16), 0, allOnes(u16), 0 };

    try testing.expect(@reduce(.And, select(all, yes, no) == yes));
    try testing.expect(@reduce(.And, select(none, yes, no) == no));
    const picked = select(valueBarrier(lanes), yes, no);
    const picked_expected: V = .{ 0x1111, 0x2222, 0x1111, 0x2222, 0x1111, 0x2222, 0x1111, 0x2222 };
    try testing.expect(@reduce(.And, picked == picked_expected));

    var x = yes;
    var y = no;
    swap(lanes, &x, &y);
    const y_expected: V = .{ 0x2222, 0x1111, 0x2222, 0x1111, 0x2222, 0x1111, 0x2222, 0x1111 };
    try testing.expect(@reduce(.And, x == y_expected));
    try testing.expect(@reduce(.And, y == picked_expected));
}

test selectBytes {
    var out: [4]u8 = @splat(0);
    const a = [_]u8{ 1, 2, 3, 4 };
    const b = [_]u8{ 9, 8, 7, 6 };
    selectBytes(0xff, &out, &a, &b);
    try testing.expectEqualSlices(u8, &a, &out);
    selectBytes(0x00, &out, &a, &b);
    try testing.expectEqualSlices(u8, &b, &out);
    // out may be an input.
    var alias = a;
    selectBytes(0xff, &alias, &b, &alias);
    try testing.expectEqualSlices(u8, &b, &alias);
}

test lookup {
    const table = [_]u8{ 0x10, 0x20, 0x30, 0x40, 0x50 };
    for (table, 0..) |expected, i| {
        try testing.expectEqual(expected, lookup(&table, i));
    }
    try testing.expectEqual(@as(u8, 0), lookup(&table, table.len));
    try testing.expectEqual(@as(u8, 0), lookup(&table, 1000));

    var bytes: [256]u8 = undefined;
    for (&bytes, 0..) |*v, i| v.* = @truncate(i);
    try testing.expectEqual(@as(u8, 0xa5), lookup(&bytes, 0xa5));
    try testing.expectEqual(@as(u8, 0xff), lookup(&bytes, 0xff));
    try testing.expectEqual(@as(u8, 0), lookup(&bytes, 300));
    try testing.expectEqual(@as(u8, 0), lookup(&bytes, math.maxInt(usize)));

    const words = [_]u32{ 0xdeadbeef, 0xcafebabe, 0x0ddba11 };
    try testing.expectEqual(@as(u32, 0xcafebabe), lookup(&words, 1));
    try testing.expectEqual(@as(u32, 0), lookup(&words, 3));

    const wide_words = [_]u128{ 1 << 100, 2 << 100 };
    try testing.expectEqual(@as(u128, 2 << 100), lookup(&wide_words, 1));
    try testing.expectEqual(@as(u128, 0), lookup(&wide_words, 2));

    const signed = [_]i8{ -1, -2, -3 };
    try testing.expectEqual(@as(i8, -2), lookup(&signed, 1));
    try testing.expectEqual(@as(i8, 0), lookup(&signed, 3));
}

test valueBarrier {
    inline for (.{ u1, u8, u16, u32, u64, u128, i32, i64 }) |T| {
        const value: T = @truncate(0x5a);
        try testing.expectEqual(value, valueBarrier(value));
    }
    const lanes: @Vector(4, u32) = .{ 1, 2, 3, 4 };
    try testing.expect(@reduce(.And, valueBarrier(lanes) == lanes));
}

test declassifyValue {
    try testing.expectEqual(@as(u32, 7), declassifyValue(@as(u32, 7)));
    try testing.expectEqual(@as(i64, -7), declassifyValue(@as(i64, -7)));
    try testing.expect(declassifyValue(true));
    try testing.expect(!declassifyValue(false));
}

test "classify and declassify" {
    var secret = [_]u8{ 1, 2, 3, 4 };
    classify(&secret);
    var equal = eq(secret, [_]u8{ 1, 2, 3, 4 });
    declassify(&equal);
    try testing.expectEqual(allOnes(u8), equal);
    declassify(&secret);
}

noinline fn opaqueSlice(bytes: []const u8) []const u8 {
    return bytes;
}

test "memcheck" {
    // Run under `just memcheck` with Valgrind: every secret byte is marked
    // undefined, and Valgrind reports a conditional jump or a load whose
    // address depends on one. The same test runs as an ordinary functional
    // test when Valgrind is absent.
    var secret = [_]u8{ 0xde, 0xad, 0xbe, 0xef };
    var other = [_]u8{ 0xde, 0xad, 0xbe, 0xef };
    classify(&secret);
    classify(&other);

    var equal = eq(&secret, &other);
    var less = lt(&secret, &other);
    var picked = select(less, @as(u8, 0xaa), @as(u8, 0xbb));
    var zero_mask = isZero(&secret);
    const table = [_]u8{ 1, 2, 3, 4, 5, 6, 7, 8 };
    var from_table = lookup(&table, secret[0] & 7);
    var left = secret[1];
    var right = secret[2];
    swap(equal, &left, &right);

    // A runtime-length slice: the length is public, the bytes are not.
    var slice_secret = [_]u8{ 0xde, 0xad, 0xbe, 0xef };
    var slice_other = [_]u8{ 0xde, 0xad, 0xbe, 0xef };
    classify(&slice_secret);
    classify(&slice_other);
    var slice_equal = eq(opaqueSlice(&slice_secret), opaqueSlice(&slice_other));

    // The slice select and the barrier take classified masks too.
    const a = [_]u8{ 1, 2, 3, 4 };
    const b = [_]u8{ 9, 8, 7, 6 };
    var out: [4]u8 = undefined;
    selectBytes(equal, &out, &a, &b);
    var barriered = valueBarrier(equal);
    var selected = select(barriered, @as(u8, 0xaa), @as(u8, 0xbb));

    // The value form of declassify is the rejection boundary: a mask, and a
    // bool built from one. Both cross memory, so the request covers them.
    const equal_value = declassifyValue(equal);
    const equal_bool = declassifyValue(equal != 0);

    // Signed and wide comparisons.
    var signed_a: i64 = -7;
    var signed_b: i64 = 9;
    classify(&signed_a);
    classify(&signed_b);
    var signed_less = lt(signed_a, signed_b);
    var wide_a: u128 = 1 << 100;
    var wide_b: u128 = (1 << 100) + 1;
    classify(&wide_a);
    classify(&wide_b);
    var wide_less = lt(wide_a, wide_b);
    const wide_table = [_]u128{ 1 << 100, 2 << 100 };
    var wide_entry = lookup(&wide_table, secret[0] & 1);

    // The comparisons, the selects, and the table read wrote no branch and
    // no secret address. Declassify before the test harness branches on the
    // results.
    declassify(&equal);
    declassify(&less);
    declassify(&picked);
    declassify(&zero_mask);
    declassify(&from_table);
    declassify(&left);
    declassify(&right);
    declassify(&slice_secret);
    declassify(&slice_other);
    declassify(&slice_equal);
    declassify(&out);
    declassify(&barriered);
    declassify(&selected);
    declassify(&signed_a);
    declassify(&signed_b);
    declassify(&signed_less);
    declassify(&wide_a);
    declassify(&wide_b);
    declassify(&wide_less);
    declassify(&wide_entry);

    try testing.expectEqual(allOnes(u8), equal);
    try testing.expectEqual(allOnes(u8), equal_value);
    try testing.expect(equal_bool);
    try testing.expectEqual(0, less);
    try testing.expectEqual(@as(u8, 0xbb), picked);
    try testing.expectEqual(0, zero_mask);
    try testing.expectEqual(@as(u8, 7), from_table);
    try testing.expectEqual(@as(u8, 0xbe), left);
    try testing.expectEqual(@as(u8, 0xad), right);
    try testing.expectEqual(allOnes(u8), slice_equal);
    try testing.expectEqualSlices(u8, &a, &out);
    try testing.expectEqual(@as(u8, 0xaa), selected);
    try testing.expectEqual(allOnes(i64), signed_less);
    try testing.expectEqual(allOnes(u128), wide_less);
    try testing.expectEqual(@as(u128, 1 << 100), wide_entry);
}

/// Wipe `buf` through its last non-zero byte, then leave the trailing zero
/// bytes alone.
///
/// A lazily mapped scratch or ring buffer has untouched zero pages that
/// should not fault into RSS when the buffer is wiped before free. The wipe
/// is a no-op when `buf` is empty or all zero. This is secret erasure, not a
/// constant-time primitive: the length of the non-zero prefix is not hidden.
pub fn wipeNonZeroPrefix(buf: []u8) void {
    if (buf.len == 0) return;
    if (memx.lastIndexOfNonZero(buf)) |last| crypto.secureZero(u8, buf[0 .. last + 1]);
}

test wipeNonZeroPrefix {
    var buf: [16]u8 = @splat(0);
    buf[0] = 1;
    buf[7] = 0xab;
    wipeNonZeroPrefix(&buf);
    for (buf) |byte| try testing.expectEqual(@as(u8, 0), byte);

    var empty: [0]u8 = .{};
    wipeNonZeroPrefix(&empty);

    var zeros: [8]u8 = @splat(0);
    wipeNonZeroPrefix(&zeros);
    try testing.expectEqualSlices(u8, &.{ 0, 0, 0, 0, 0, 0, 0, 0 }, &zeros);
}
