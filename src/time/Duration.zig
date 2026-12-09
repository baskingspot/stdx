//! A nonnegative elapsed time in one 64-bit word.
//!
//! Conversions from `std.Io.Duration` reject negative or unrepresentable values.
//! Unit constructors reject multiplication overflow. A `u64` nanosecond value
//! covers almost 585 years; an event loop never needs std's wider range here.
//!
//! `parse` reads Go's `time.ParseDuration` syntax, the syntax direnv
//! configuration already uses. It is integer-only: no float,
//! no allocation, one pass. A fraction is truncated to whole nanoseconds by
//! exact decimal arithmetic, so a value with more digits than a `float64` holds
//! is still exact. Go computes the fraction in `float64` and `maxInt(i64)` caps
//! its range; the two places this parser intentionally returns a different
//! value are called out on `parse`.

const std = @import("std");
const Io = std.Io;
const math = std.math;
const time = std.time;
const testing = std.testing;

const Duration = @This();

nanoseconds: u64,

pub const zero: Duration = .{ .nanoseconds = 0 };

pub const Error = error{
    /// A std value is negative or does not fit in a `u64`, or arithmetic exceeds
    /// the duration's range.
    OutOfRange,
};

pub const ParseError = error{
    /// The text does not start a component: no digit, no `.`, or a sign with
    /// nothing after it. Also `.s`, where a dot has no digits on either side.
    InvalidSyntax,
    /// A number with no unit after it, as in `5` or `1m30`.
    MissingUnit,
    /// A unit that is not `ns`, `us`, `µs`, `μs`, `ms`, `s`, `m`, or `h`.
    InvalidUnit,
    /// A leading `-` and a nonzero value. `Duration` cannot represent it, so
    /// `-5s` fails while `-0` and `-0s` parse as zero.
    Negative,
    /// The value does not fit in `u64` nanoseconds.
    Overflow,
};

pub fn fromNanoseconds(value: u64) Duration {
    return .{ .nanoseconds = value };
}

pub fn fromMicroseconds(value: u64) Error!Duration {
    return scaled(value, time.ns_per_us);
}

pub fn fromMilliseconds(value: u64) Error!Duration {
    return scaled(value, time.ns_per_ms);
}

pub fn fromSeconds(value: u64) Error!Duration {
    return scaled(value, time.ns_per_s);
}

/// Construct known nanoseconds without a failing unit conversion.
pub fn fromNanosecondsComptime(comptime value: u64) Duration {
    return .fromNanoseconds(value);
}

/// Convert known microseconds. Overflow is a compile error.
pub fn fromMicrosecondsComptime(comptime value: u64) Duration {
    return scaledComptime(value, time.ns_per_us);
}

/// Convert known milliseconds. Overflow is a compile error.
pub fn fromMillisecondsComptime(comptime value: u64) Duration {
    return scaledComptime(value, time.ns_per_ms);
}

/// Convert known seconds. Overflow is a compile error.
pub fn fromSecondsComptime(comptime value: u64) Duration {
    return scaledComptime(value, time.ns_per_s);
}

/// Convert a std duration without accepting a negative elapsed time.
pub fn fromStd(duration: Io.Duration) Error!Duration {
    const value: u64 = math.cast(u64, duration.nanoseconds) orelse return error.OutOfRange;
    return .fromNanoseconds(value);
}

/// Widen the duration for a std wait. Every value fits std's `i96`.
pub fn toStd(self: Duration) Io.Duration {
    return .fromNanoseconds(self.nanoseconds);
}

pub fn toMicroseconds(self: Duration) u64 {
    return self.nanoseconds / time.ns_per_us;
}

pub fn toMilliseconds(self: Duration) u64 {
    return self.nanoseconds / time.ns_per_ms;
}

pub fn toSeconds(self: Duration) u64 {
    return self.nanoseconds / time.ns_per_s;
}

pub fn add(self: Duration, other: Duration) Error!Duration {
    return .fromNanoseconds(math.add(u64, self.nanoseconds, other.nanoseconds) catch
        return error.OutOfRange);
}

pub fn format(self: Duration, writer: *Io.Writer) Io.Writer.Error!void {
    return self.toStd().format(writer);
}

/// Parse Go's `time.ParseDuration` syntax: a possibly signed sequence of
/// decimal numbers, each with an optional fraction and a unit, such as
/// `300ms`, `-1.5h`, or `2h45m`. Units are `ns`, `us`, `µs` (U+00B5), `μs`
/// (U+03BC), `ms`, `s`, `m`, and `h`. A fraction is allowed on any component,
/// not only the last: `1.5h30m` and `10.5s4m` parse. A bare `0` is the only
/// unitless value; `00` is a number without a unit and fails.
///
/// The value is exact decimal arithmetic, truncated toward zero at whole
/// nanoseconds. Go computes the fraction in `float64`, so it rounds a long
/// fraction to the nearest representable value; this parser returns the exact
/// truncation instead. `0.3333333333333333333h` is the visible case: Go returns
/// `20m`, while the exact value is one nanosecond short of it. Go's rounding
/// can go either way: `1.9999999999999999999ns` is 2ns in Go and 1ns here, and
/// `9223372036854775807.9999999999999999999ns` is an overflow in Go while the
/// exact value is `maxInt(i64)` and parses here.
///
/// The range is this type's `u64`, wider than Go's `int64` nanoseconds. A value
/// Go rejects as overflow is accepted when it fits in `u64`. A leading `-` is
/// accepted only when the value is zero, because the type is unsigned; any
/// other negative value is `error.Negative`. Zero includes a fraction that
/// truncates away: `-0.9999999999999999999ns` is zero here while Go's float
/// rounds it to -1ns.
///
/// Runs at compile time: `comptime Duration.parse("1h") catch unreachable` is
/// evaluated by the compiler. `parseComptime` reports the error text there.
pub fn parse(text: []const u8) ParseError!Duration {
    var s = text;
    var negative = false;
    if (s.len != 0) switch (s[0]) {
        '-' => {
            negative = true;
            s = s[1..];
        },
        '+' => s = s[1..],
        else => {},
    };

    // Go special-cases a bare zero after the sign, so `-0` and `+0` are zero
    // without a unit. `00` is not the special case and falls through to
    // MissingUnit.
    if (s.len == 1 and s[0] == '0') return zero;
    if (s.len == 0) return error.InvalidSyntax;

    // A single digit and a one-byte unit is the shortest duration text and the
    // shape a config file usually holds (`5s`, `1m`, `2h`). The general loop
    // would reach the same value through a table lookup; this skips it.
    if (s.len == 2 and isDigit(s[0])) {
        const factor: ?u64 = switch (s[1]) {
            's' => time.ns_per_s,
            'm' => time.ns_per_min,
            'h' => time.ns_per_hour,
            else => null,
        };
        if (factor) |nanos| {
            const value = @as(u64, s[0] - '0') * nanos;
            if (negative and value != 0) return error.Negative;
            return .fromNanoseconds(value);
        }
    }

    var total: u64 = 0;
    while (s.len != 0) {
        var i: usize = 0;
        var integer: u64 = 0;
        var integer_digits: usize = 0;
        // Nineteen decimal digits always fit in a u64: 10^19 - 1 is below
        // maxInt(u64). Wrapping here cannot wrap, and it keeps the overflow
        // check out of the common path. Digit twenty and later take the slow
        // loop below.
        while (integer_digits < 19 and i < s.len and isDigit(s[i])) : (i += 1) {
            integer = integer *% 10 +% @as(u64, s[i] - '0');
            integer_digits += 1;
        }
        while (i < s.len and isDigit(s[i])) : (i += 1) {
            const digit = @as(u64, s[i] - '0');
            if (integer > math.maxInt(u64) / 10) return error.Overflow;
            const next = integer * 10;
            if (next > math.maxInt(u64) - digit) return error.Overflow;
            integer = next + digit;
        }

        var fraction: Fraction = .{ .value = 0, .digits = 0, .tail = "" };
        if (i < s.len and s[i] == '.') {
            i += 1;
            const parsed = parseFraction(s, i);
            fraction = parsed.fraction;
            i = parsed.next;
        }
        // Go requires a digit before or after the dot. `5.s` has one before;
        // `.s` has neither.
        if (integer_digits == 0 and fraction.digits == 0) return error.InvalidSyntax;

        if (i == s.len or isDigit(s[i]) or s[i] == '.')
            return error.MissingUnit;
        const matched = try matchUnit(s[i..]);
        i += matched.len;

        const component = try componentNanos(matched.unit, integer, fraction);
        if (total > math.maxInt(u64) - component) return error.Overflow;
        total += component;
        s = s[i..];
    }

    if (negative and total != 0) return error.Negative;
    return .fromNanoseconds(total);
}

/// Parse a literal at compile time, reporting the text and error on failure.
pub fn parseComptime(comptime text: []const u8) Duration {
    return comptime parse(text) catch |err|
        @compileError(@errorName(err) ++ " in: " ++ text);
}

fn isDigit(c: u8) bool {
    return c -% '0' < 10;
}

const Fraction = struct {
    /// The first nineteen digits after the dot, as an integer.
    value: u64,
    /// How many digits are in `value`: 0 through 19.
    digits: u8,
    /// Digits after the nineteenth, if any. They are below one nanosecond for
    /// every unit, but they can still carry a truncation across a whole
    /// nanosecond at an exact boundary; `fractionNanos` compares them.
    tail: []const u8,
};

fn parseFraction(s: []const u8, start: usize) struct { fraction: Fraction, next: usize } {
    var i = start;
    var value: u64 = 0;
    var digits: u8 = 0;
    // The same nineteen-digit bound as the integer part.
    while (digits < 19 and i < s.len and isDigit(s[i])) : (i += 1) {
        value = value *% 10 +% @as(u64, s[i] - '0');
        digits += 1;
    }
    var tail: []const u8 = "";
    if (i < s.len and isDigit(s[i])) {
        const tail_start = i;
        while (i < s.len and isDigit(s[i])) i += 1;
        tail = s[tail_start..i];
    }
    return .{ .fraction = .{ .value = value, .digits = digits, .tail = tail }, .next = i };
}

/// The six units, each a mantissa times a power of ten nanoseconds. The split
/// turns a fraction into a decimal shift for the common case where its digit
/// count is at most the exponent: `1.5s` is `5 * 10^8`, not a division.
const Unit = enum(u3) { ns, us, ms, s, m, h };

const UnitInfo = struct {
    nanos: u64,
    /// The largest integer part that cannot overflow `nanos` when multiplied.
    /// Precomputed so the hot path compares instead of dividing.
    integer_limit: u64,
    mantissa: u64,
    exponent: u8,
};

const unit_infos = [6]UnitInfo{
    .{
        .nanos = 1,
        .integer_limit = math.maxInt(u64),
        .mantissa = 1,
        .exponent = 0,
    },
    .{
        .nanos = time.ns_per_us,
        .integer_limit = math.maxInt(u64) / time.ns_per_us,
        .mantissa = 1,
        .exponent = 3,
    },
    .{
        .nanos = time.ns_per_ms,
        .integer_limit = math.maxInt(u64) / time.ns_per_ms,
        .mantissa = 1,
        .exponent = 6,
    },
    .{
        .nanos = time.ns_per_s,
        .integer_limit = math.maxInt(u64) / time.ns_per_s,
        .mantissa = 1,
        .exponent = 9,
    },
    .{
        .nanos = time.ns_per_min,
        .integer_limit = math.maxInt(u64) / time.ns_per_min,
        .mantissa = 6,
        .exponent = 10,
    },
    .{
        .nanos = time.ns_per_hour,
        .integer_limit = math.maxInt(u64) / time.ns_per_hour,
        .mantissa = 36,
        .exponent = 11,
    },
};

const powers_of_ten = [20]u64{
    1,
    10,
    100,
    1_000,
    10_000,
    100_000,
    1_000_000,
    10_000_000,
    100_000_000,
    1_000_000_000,
    10_000_000_000,
    100_000_000_000,
    1_000_000_000_000,
    10_000_000_000_000,
    100_000_000_000_000,
    1_000_000_000_000_000,
    10_000_000_000_000_000,
    100_000_000_000_000_000,
    1_000_000_000_000_000_000,
    10_000_000_000_000_000_000,
};

/// `fraction_scales[unit][digits]` is `nanos / 10^digits` when that is exact,
/// which it is for every digit count up to the unit's exponent. A fraction with
/// more digits than that takes the division path.
const fraction_scales = blk: {
    var table: [6][20]u64 = @splat(@splat(0));
    for (unit_infos, 0..) |info, unit| {
        var digits: usize = 0;
        while (digits <= info.exponent) : (digits += 1) {
            table[unit][digits] = info.mantissa * powers_of_ten[info.exponent - digits];
        }
    }
    break :blk table;
};

const UnitMatch = struct { unit: Unit, len: usize };

/// Match one unit at the front of `s` and return its byte length. A unit ends at
/// the next digit or dot; a letter there means the whole run is the unit, so it
/// is unknown. `s` is nonempty and does not start a number.
fn matchUnit(s: []const u8) ParseError!UnitMatch {
    switch (s[0]) {
        'n' => if (s.len >= 2 and s[1] == 's' and unitBoundary(s, 2))
            return .{ .unit = .ns, .len = 2 },
        'u' => if (s.len >= 2 and s[1] == 's' and unitBoundary(s, 2))
            return .{ .unit = .us, .len = 2 },
        'm' => {
            // `m` followed by a digit, a dot, or the end is the minute unit and
            // is the common shape (`1m30s`). Only look for `ms` when it is not.
            if (unitBoundary(s, 1)) return .{ .unit = .m, .len = 1 };
            if (s.len >= 2 and s[1] == 's' and unitBoundary(s, 2))
                return .{ .unit = .ms, .len = 2 };
        },
        's' => if (unitBoundary(s, 1)) return .{ .unit = .s, .len = 1 },
        'h' => if (unitBoundary(s, 1)) return .{ .unit = .h, .len = 1 },
        // U+00B5 MICRO SIGN and U+03BC GREEK SMALL LETTER MU, each followed by
        // an ASCII s. Go accepts both spellings.
        0xC2 => if (s.len >= 3 and s[1] == 0xB5 and s[2] == 's' and unitBoundary(s, 3))
            return .{ .unit = .us, .len = 3 },
        0xCE => if (s.len >= 3 and s[1] == 0xBC and s[2] == 's' and unitBoundary(s, 3))
            return .{ .unit = .us, .len = 3 },
        else => {},
    }
    return error.InvalidUnit;
}

/// A unit ends at the next digit or dot. Any other byte means the unit runs
/// further, so the candidate above is only a prefix of an unknown unit.
fn unitBoundary(s: []const u8, index: usize) bool {
    return index == s.len or isDigit(s[index]) or s[index] == '.';
}

fn componentNanos(unit: Unit, integer: u64, fraction: Fraction) ParseError!u64 {
    const info = unit_infos[@backingInt(unit)];
    if (integer > info.integer_limit) return error.Overflow;
    const whole = integer * info.nanos;
    // No fraction digits, a zero fraction, or a nanosecond unit: the fraction
    // is below one nanosecond and truncates to zero. This is the common path.
    if (fraction.value == 0 or info.exponent == 0) return whole;
    const part = fractionNanos(unit, info, fraction);
    if (whole > math.maxInt(u64) - part) return error.Overflow;
    return whole + part;
}

fn fractionNanos(unit: Unit, info: UnitInfo, fraction: Fraction) u64 {
    const digits = fraction.digits;
    if (digits <= info.exponent) {
        // nanos = mantissa * 10^exponent, so the shift is exact.
        return fraction.value * fraction_scales[@backingInt(unit)][digits];
    }

    // Here the fraction needs a division by 10^(digits - exponent). Split the
    // digits so every intermediate fits: `high * mantissa` is below one unit,
    // and `low * mantissa` fits because a large shift only occurs for a
    // mantissa of 1 (ns, us, ms, s), while 6 and 36 occur only at shifts 9
    // and 8. See the comment on `unit_infos`.
    const shift = digits - info.exponent;
    const divisor = powers_of_ten[shift];
    const high = fraction.value / divisor;
    const low = fraction.value - high * divisor;
    const low_product = low * info.mantissa;
    const low_quotient = low_product / divisor;
    var result = high * info.mantissa + low_quotient;

    // The tail can carry the truncation across a whole nanosecond when the
    // remainder is within one mantissa of the divisor. Compare the tail with
    // the threshold exactly, digit by digit.
    if (fraction.tail.len != 0) {
        const gap = divisor - (low_product - low_quotient * divisor);
        if (gap < info.mantissa and tailAtLeast(gap, info.mantissa, fraction.tail))
            result += 1;
    }
    return result;
}

/// True when the decimal fraction `0.(tail)` is at least `threshold /
/// denominator`. Both are below one, so the long division starts with a zero
/// integer part. A terminating threshold compares true on equality.
fn tailAtLeast(threshold: u64, denominator: u64, tail: []const u8) bool {
    var remainder = threshold;
    for (tail) |byte| {
        remainder *= 10;
        const digit = @as(u64, byte - '0');
        const quotient = remainder / denominator;
        if (digit != quotient) return digit > quotient;
        remainder -= quotient * denominator;
        if (remainder == 0) return true;
    }
    return remainder == 0;
}

fn scaled(value: u64, factor: u64) Error!Duration {
    return .fromNanoseconds(math.mul(u64, value, factor) catch return error.OutOfRange);
}

fn scaledComptime(comptime value: u64, comptime factor: u64) Duration {
    return comptime fromNanoseconds(math.mul(u64, value, factor) catch
        @compileError("duration does not fit in u64 nanoseconds"));
}

test Duration {
    try testing.expectEqual(@as(usize, 8), @sizeOf(Duration));
    try testing.expectEqual(@as(usize, 8), @alignOf(Duration));
    try testing.expectEqual(@as(u64, 0), Duration.zero.nanoseconds);
}

test "unit constructors distinguish the input units" {
    const duration: Duration = try .fromMilliseconds(250);
    try testing.expectEqual(@as(u64, 250_000_000), duration.nanoseconds);
    const assigned = Duration.fromNanoseconds(250_000_000);
    try testing.expectEqual(@as(u64, 250), assigned.toMilliseconds());
    try testing.expectEqual(@as(u64, 2), (try Duration.fromSeconds(2)).toSeconds());
    const measured: Duration = try .fromMicroseconds(3_000);
    try testing.expectEqual(@as(u64, 3_000), measured.toMicroseconds());
    try testing.expectError(error.OutOfRange, Duration.fromSeconds(math.maxInt(u64)));
    const sum = Duration.fromNanoseconds(math.maxInt(u64)).add(.fromNanoseconds(1));
    try testing.expectError(error.OutOfRange, sum);
}

test "compile-time unit conversions return values" {
    const microseconds: Duration = .fromMicrosecondsComptime(42);
    try testing.expectEqual(@as(u64, 42_000), microseconds.nanoseconds);
    const milliseconds: Duration = .fromMillisecondsComptime(42);
    try testing.expectEqual(@as(u64, 42_000_000), milliseconds.nanoseconds);
    const seconds: Duration = .fromSecondsComptime(42);
    try testing.expectEqual(@as(u64, 42_000_000_000), seconds.nanoseconds);
}

test "std conversion rejects negative values and preserves the rest" {
    try testing.expectError(error.OutOfRange, Duration.fromStd(.fromSeconds(-1)));
    const beyond: Io.Duration = .fromNanoseconds(@as(i96, math.maxInt(u64)) + 1);
    try testing.expectError(error.OutOfRange, Duration.fromStd(beyond));
    for ([_]i96{ 0, 1, time.ns_per_s, math.maxInt(u64) }) |nanoseconds| {
        const converted: Duration = try .fromStd(.fromNanoseconds(nanoseconds));
        try testing.expectEqual(nanoseconds, converted.toStd().nanoseconds);
    }

    var buffer: [32]u8 = undefined;
    var writer: Io.Writer = .fixed(&buffer);
    try (try Duration.fromMilliseconds(1500)).format(&writer);
    try testing.expectEqualStrings("1.5s", writer.buffered());
}

test parse {
    const Case = struct { text: []const u8, nanoseconds: u64 };
    // Go's parseDurationTests, less the signed values (below), plus zirenv's
    // accepted cases. The two exact-fraction cases are in their own test.
    const cases = [_]Case{
        .{ .text = "0", .nanoseconds = 0 },
        .{ .text = "5s", .nanoseconds = 5 * time.ns_per_s },
        .{ .text = "30s", .nanoseconds = 30 * time.ns_per_s },
        .{ .text = "1478s", .nanoseconds = 1478 * time.ns_per_s },
        .{ .text = "+5s", .nanoseconds = 5 * time.ns_per_s },
        .{ .text = "5.0s", .nanoseconds = 5 * time.ns_per_s },
        .{ .text = "5.6s", .nanoseconds = 5 * time.ns_per_s + 600 * time.ns_per_ms },
        .{ .text = "5.s", .nanoseconds = 5 * time.ns_per_s },
        .{ .text = ".5s", .nanoseconds = 500 * time.ns_per_ms },
        .{ .text = "1.0s", .nanoseconds = time.ns_per_s },
        .{ .text = "1.00s", .nanoseconds = time.ns_per_s },
        .{ .text = "1.004s", .nanoseconds = time.ns_per_s + 4 * time.ns_per_ms },
        .{ .text = "1.0040s", .nanoseconds = time.ns_per_s + 4 * time.ns_per_ms },
        .{ .text = "100.00100s", .nanoseconds = 100 * time.ns_per_s + time.ns_per_ms },
        .{ .text = "10ns", .nanoseconds = 10 },
        .{ .text = "11us", .nanoseconds = 11 * time.ns_per_us },
        .{ .text = "12µs", .nanoseconds = 12 * time.ns_per_us },
        .{ .text = "12μs", .nanoseconds = 12 * time.ns_per_us },
        .{ .text = "13ms", .nanoseconds = 13 * time.ns_per_ms },
        .{ .text = "14s", .nanoseconds = 14 * time.ns_per_s },
        .{ .text = "15m", .nanoseconds = 15 * time.ns_per_min },
        .{ .text = "16h", .nanoseconds = 16 * time.ns_per_hour },
        .{ .text = "3h30m", .nanoseconds = 3 * time.ns_per_hour + 30 * time.ns_per_min },
        .{
            .text = "10.5s4m",
            .nanoseconds = 4 * time.ns_per_min + 10 * time.ns_per_s + 500 * time.ns_per_ms,
        },
        .{
            .text = "1.5h30m",
            .nanoseconds = time.ns_per_hour + 30 * time.ns_per_min + 30 * time.ns_per_min,
        },
        .{
            .text = "1h2m3s4ms5us6ns",
            .nanoseconds = time.ns_per_hour + 2 * time.ns_per_min + 3 * time.ns_per_s +
                4 * time.ns_per_ms + 5 * time.ns_per_us + 6,
        },
        .{
            .text = "39h9m14.425s",
            .nanoseconds = 39 * time.ns_per_hour + 9 * time.ns_per_min +
                14 * time.ns_per_s + 425 * time.ns_per_ms,
        },
        .{ .text = "52763797000ns", .nanoseconds = 52763797000 },
        .{ .text = "9007199254740993ns", .nanoseconds = 1 << 53 | 1 },
        .{ .text = "9223372036854775807ns", .nanoseconds = math.maxInt(i64) },
        .{ .text = "9223372036854775.807us", .nanoseconds = math.maxInt(i64) },
        .{ .text = "9223372036s854ms775us807ns", .nanoseconds = math.maxInt(i64) },
        .{ .text = "500ms", .nanoseconds = 500 * time.ns_per_ms },
        .{ .text = "2h", .nanoseconds = 2 * time.ns_per_hour },
        .{ .text = "0s", .nanoseconds = 0 },
        .{ .text = "0.0s", .nanoseconds = 0 },
        .{ .text = "00.00s", .nanoseconds = 0 },
        .{ .text = "0.0000000009s", .nanoseconds = 0 },
        .{ .text = "00000000000000000001s", .nanoseconds = time.ns_per_s },
    };
    for (cases) |case| {
        const parsed: Duration = try .parse(case.text);
        try testing.expectEqual(case.nanoseconds, parsed.nanoseconds);
    }

    try testing.expectError(error.Negative, Duration.parse("-5s"));
    try testing.expectError(error.Negative, Duration.parse("-2m3.4s"));
    try testing.expectError(error.Negative, Duration.parse("-9223372036854775808ns"));
    try testing.expectError(error.Negative, Duration.parse("-9223372036854775.808us"));
    try testing.expectError(error.Negative, Duration.parse("-9223372036s854ms775us808ns"));
    try testing.expectError(error.Negative, Duration.parse("-2562047h47m16.854775808s"));
    try testing.expectError(error.Negative, Duration.parse("-9223372036854775809ns"));

    // A negative zero is zero in Go, and zero is representable here. The last
    // case is also a float64 disagreement: Go rounds it to -1ns.
    for ([_][]const u8{
        "-0", "+0", "-0s", "-0.0s", "-0.0000000009s", "-0.9999999999999999999ns",
    }) |text| {
        const parsed: Duration = try .parse(text);
        try testing.expectEqual(@as(u64, 0), parsed.nanoseconds);
    }
}

test "parse errors" {
    const Case = struct { text: []const u8, expected: Duration.ParseError };
    const cases = [_]Case{
        .{ .text = "", .expected = error.InvalidSyntax },
        .{ .text = "-", .expected = error.InvalidSyntax },
        .{ .text = "+", .expected = error.InvalidSyntax },
        .{ .text = "s", .expected = error.InvalidSyntax },
        .{ .text = ".", .expected = error.InvalidSyntax },
        .{ .text = "-.", .expected = error.InvalidSyntax },
        .{ .text = ".s", .expected = error.InvalidSyntax },
        .{ .text = "+.s", .expected = error.InvalidSyntax },
        .{ .text = "--5s", .expected = error.InvalidSyntax },
        .{ .text = "+-5s", .expected = error.InvalidSyntax },
        .{ .text = " 5s", .expected = error.InvalidSyntax },
        .{ .text = "1s ", .expected = error.InvalidUnit },
        .{ .text = "1s-", .expected = error.InvalidUnit },
        .{ .text = "\x85\x85", .expected = error.InvalidSyntax },
        .{ .text = "\xef\xbf\xbd", .expected = error.InvalidSyntax },
        .{ .text = "hello \xef\xbf\xbd world", .expected = error.InvalidSyntax },

        .{ .text = "3", .expected = error.MissingUnit },
        .{ .text = "00", .expected = error.MissingUnit },
        .{ .text = "5.", .expected = error.MissingUnit },
        .{ .text = ".5", .expected = error.MissingUnit },
        .{ .text = "5..s", .expected = error.MissingUnit },
        .{ .text = "1.2.3s", .expected = error.MissingUnit },
        .{ .text = "1.2s.3", .expected = error.MissingUnit },
        .{ .text = "1m30", .expected = error.MissingUnit },
        .{ .text = "1s2", .expected = error.MissingUnit },

        .{ .text = "1d", .expected = error.InvalidUnit },
        .{ .text = "1n", .expected = error.InvalidUnit },
        .{ .text = "1u", .expected = error.InvalidUnit },
        .{ .text = "1µ", .expected = error.InvalidUnit },
        .{ .text = "1μ", .expected = error.InvalidUnit },
        .{ .text = "1µx", .expected = error.InvalidUnit },
        .{ .text = "1μx", .expected = error.InvalidUnit },
        .{ .text = "1ss", .expected = error.InvalidUnit },
        .{ .text = "1mss", .expected = error.InvalidUnit },
        .{ .text = "1sx", .expected = error.InvalidUnit },
        .{ .text = "1mx", .expected = error.InvalidUnit },
        .{ .text = "1 ", .expected = error.InvalidUnit },
        .{ .text = "1\t", .expected = error.InvalidUnit },
        .{ .text = "\xef\xbf\xbd hello", .expected = error.InvalidSyntax },

        .{ .text = "-5s", .expected = error.Negative },
        .{ .text = "-1ns", .expected = error.Negative },
        .{ .text = "-0.000000001s", .expected = error.Negative },

        .{ .text = "18446744073709551616ns", .expected = error.Overflow },
        .{ .text = "18446744073709551615.999999999s", .expected = error.Overflow },
        .{ .text = "100000000000000000000s", .expected = error.Overflow },
        .{ .text = "18446744073709551615ns1ns", .expected = error.Overflow },
        .{ .text = "18446744073709551615h", .expected = error.Overflow },
    };
    for (cases) |case| {
        try testing.expectError(case.expected, Duration.parse(case.text));
    }
}

test "parse fractions truncate exactly" {
    // Go computes the fraction in float64. These are the exact truncations.
    const Case = struct { text: []const u8, nanoseconds: u64 };
    const cases = [_]Case{
        // Go returns 20m; the exact value is one nanosecond less.
        .{ .text = "0.3333333333333333333h", .nanoseconds = 20 * time.ns_per_min - 1 },
        .{
            .text = "0.830103483285477580700h",
            .nanoseconds = 49 * time.ns_per_min + 48 * time.ns_per_s + 372539827,
        },
        .{ .text = "0.100000000000000000000h", .nanoseconds = 6 * time.ns_per_min },
        .{ .text = "0.1234567890123456789h", .nanoseconds = 444444440444 },
        .{ .text = "0.12345678901234567890123456789h", .nanoseconds = 444444440444 },
        .{ .text = "0.0000000001s", .nanoseconds = 0 },
        .{ .text = "1.0000000001s", .nanoseconds = time.ns_per_s },
        .{ .text = "0.00000000000000000001s", .nanoseconds = 0 },
        // Go's float64 rounds these up; the exact truncation does not.
        .{ .text = "0.9999999999999999999ns", .nanoseconds = 0 },
        .{ .text = "1.9999999999999999999ns", .nanoseconds = 1 },
        // The exact value is maxInt(i64); Go rounds the fraction up and
        // rejects it as overflow.
        .{ .text = "9223372036854775807.9999999999999999999ns", .nanoseconds = math.maxInt(i64) },
        // Fifty nines on an hour is below one hour, by far less than a
        // nanosecond, but the truncation must not round up.
        .{
            .text = "0.99999999999999999999999999999999999999999999999999h",
            .nanoseconds = time.ns_per_hour - 1,
        },
        // The first nineteen digits leave a remainder of four, and the tail
        // carries it across the next nanosecond. Exact: 4ns.
        .{
            .text = "0.000000000001111111199999999999999999999999999999999999999999h",
            .nanoseconds = 4,
        },
    };
    for (cases) |case| {
        const parsed: Duration = try .parse(case.text);
        try testing.expectEqual(case.nanoseconds, parsed.nanoseconds);
    }
}

test "parse range is the whole u64" {
    // Go's int64 cap rejects these; a u64 nanosecond value holds them.
    const cases = [_]struct { text: []const u8, nanoseconds: u64 }{
        .{ .text = "9223372036854775808ns", .nanoseconds = 1 << 63 },
        .{ .text = "9223372036854775810ns", .nanoseconds = (1 << 63) + 2 },
        .{ .text = "9223372036854775.808us", .nanoseconds = 1 << 63 },
        .{ .text = "9223372036854ms775us808ns", .nanoseconds = 1 << 63 },
        .{ .text = "3000000h", .nanoseconds = 3_000_000 * time.ns_per_hour },
        .{ .text = "18446744073709551615ns", .nanoseconds = math.maxInt(u64) },
        .{ .text = "18446744073709551615.9ns", .nanoseconds = math.maxInt(u64) },
        .{ .text = "18446744073s709551615ns", .nanoseconds = math.maxInt(u64) },
    };
    for (cases) |case| {
        const parsed: Duration = try .parse(case.text);
        try testing.expectEqual(case.nanoseconds, parsed.nanoseconds);
    }
}

test "parse widens to std" {
    const parsed: Duration = try .parse("2h45m");
    const std_duration = parsed.toStd();
    try testing.expectEqual(
        @as(i96, 2 * time.ns_per_hour + 45 * time.ns_per_min),
        std_duration.nanoseconds,
    );
    const round_trip: Duration = try .fromStd(std_duration);
    try testing.expectEqual(parsed.nanoseconds, round_trip.nanoseconds);
}

test "fuzz parse" {
    try testing.fuzz({}, fuzzParse, .{
        .corpus = &.{
            "5s",
            "1m30s",
            "1.5s",
            "1h2m3s4ms5us6ns",
            "0",
            "",
            "5",
            "5x",
            "-5s",
            "1µs",
            "1μs",
            "0.3333333333333333333h",
            "18446744073709551615ns",
            "18446744073709551616ns",
        },
    });
}

fn fuzzParse(_: void, smith: *testing.Smith) anyerror!void {
    var bytes: [64]u8 = undefined;
    const length: usize = @intCast(smith.slice(&bytes));
    _ = Duration.parse(bytes[0..length]) catch Duration.zero;

    // The same bytes mapped into the syntax, so the fuzzer also reaches
    // accepted values and the decrement paths around the nineteen-digit bound.
    const alphabet = "0123456789.nsumh+- ";
    for (bytes[0..length]) |*byte| byte.* = alphabet[byte.* % alphabet.len];
    _ = Duration.parse(bytes[0..length]) catch Duration.zero;
}

test "parse runs at compile time" {
    const parsed = comptime Duration.parse("1h2m3.5s") catch unreachable;
    try testing.expectEqual(
        @as(u64, 3723 * time.ns_per_s + 500 * time.ns_per_ms),
        parsed.nanoseconds,
    );

    const literal: Duration = .parseComptime("2h45m");
    try testing.expectEqual(
        @as(u64, 2 * time.ns_per_hour + 45 * time.ns_per_min),
        literal.nanoseconds,
    );
}
