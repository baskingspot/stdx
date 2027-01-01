//! The time module's benchmarks: the RFC 3339 formatter, the cached clock
//! read, and `Duration.parse` against the two parsers it replaces.
//!
//! `Go` is a straight port of Go's `time.ParseDuration`: the same
//! `leadingInt`/`leadingFraction` structure, the same `float64` fraction, and
//! the same `int64` range checks. `Zirenv` is `parseMs` from zirenv's
//! `warn.zig`, a `parseFloat` over the same text that returns milliseconds.
//! Both return a value the sink consumes, so neither can be folded away.

const std = @import("std");
const ascii = std.ascii;
const Io = std.Io;
const mem = std.mem;
const time = std.time;

const stdx = @import("stdx");
const timex = stdx.time;
const testingx = @import("testingx");

pub fn benchmarkWriteRfc3339Millis(b: *testingx.B) !void {
    var buffer: [40]u8 = undefined;
    var sink: usize = 0;
    defer b.keepAlive(sink);
    var i: u64 = 0;
    while (try b.loop()) : (i +%= 1) {
        var writer: Io.Writer = .fixed(&buffer);
        const timestamp: Io.Timestamp = .fromNanoseconds(
            1_700_000_000_000_000_000 + @as(i96, @intCast(i)) * 1_000_000,
        );
        try timex.writeRfc3339(&writer, timestamp, .milliseconds);
        sink +%= writer.buffered().len;
    }
}

pub fn benchmarkCachedClockRead(b: *testingx.B) !void {
    var clock: timex.CachedClock(.awake) = .init;
    _ = clock.refresh();

    var sink: i128 = 0;
    defer b.keepAlive(sink);
    while (try b.loop()) {
        const hidden = b.blackBox(&clock);
        sink +%= @as(i128, hidden.now().nanoseconds);
    }
}

const Case = struct { name: []const u8, text: []const u8 };

const parse_cases = [_]Case{
    .{ .name = "5s", .text = "5s" },
    .{ .name = "1m30s", .text = "1m30s" },
    .{ .name = "1.5s", .text = "1.5s" },
    .{ .name = "2h45m", .text = "2h45m" },
    .{ .name = "0", .text = "0" },
    .{
        .name = "30-components",
        .text = "1h2m3s4ms5us6ns7h8m9s10ms11us12ns13h14m15s16ms17us18ns" ++
            "19h20m21s22ms23us24ns25h26m27s28ms29us30ns",
    },
    .{ .name = "invalid", .text = "1h2m3x" },
};

const Implementation = enum { stdx, go, zirenv };

pub fn benchmarkParseDuration(b: *testingx.B) !void {
    try runParseCases(b, .stdx);
}

pub fn benchmarkParseDurationGo(b: *testingx.B) !void {
    try runParseCases(b, .go);
}

pub fn benchmarkParseDurationZirenv(b: *testingx.B) !void {
    try runParseCases(b, .zirenv);
}

fn runParseCases(b: *testingx.B, comptime implementation: Implementation) !void {
    inline for (parse_cases) |case| {
        _ = try b.run(case.name, Runner(case.text, implementation).run);
    }
}

fn Runner(comptime text: []const u8, comptime implementation: Implementation) type {
    return struct {
        fn run(b: *testingx.B) !void {
            var sink: u64 = 0;
            defer b.keepAlive(sink);
            while (try b.loop()) {
                const hidden = b.blackBox(text);
                sink +%= switch (implementation) {
                    .stdx => (timex.Duration.parse(hidden) catch timex.Duration.zero).nanoseconds,
                    .go => goParseDuration(hidden) catch 0,
                    .zirenv => zirenvParseMs(hidden) catch 0,
                };
            }
        }
    };
}

/// Go caps a duration at `1<<63` nanoseconds while parsing.
const go_limit = @as(u64, 1) << 63;

fn goParseDuration(text: []const u8) !u64 {
    var s = text;
    var total: u64 = 0;
    var negative = false;
    if (s.len != 0) {
        if (s[0] == '-' or s[0] == '+') {
            negative = s[0] == '-';
            s = s[1..];
        }
    }
    if (mem.eql(u8, s, "0")) return 0;
    if (s.len == 0) return error.Invalid;

    while (s.len != 0) {
        if (!(s[0] == '.' or (s[0] >= '0' and s[0] <= '9'))) return error.Invalid;

        const before = s.len;
        const integer = goLeadingInt(s);
        if (integer.overflow) return error.Invalid;
        var value = integer.value;
        s = integer.rest;
        const has_integer = before != s.len;

        var fraction: u64 = 0;
        var scale: f64 = 1;
        var has_fraction = false;
        if (s.len != 0 and s[0] == '.') {
            s = s[1..];
            const before_fraction = s.len;
            const parsed = goLeadingFraction(s);
            fraction = parsed.value;
            scale = parsed.scale;
            s = parsed.rest;
            has_fraction = before_fraction != s.len;
        }
        if (!has_integer and !has_fraction) return error.Invalid;

        var i: usize = 0;
        while (i < s.len) : (i += 1) {
            const c = s[i];
            if (c == '.' or (c >= '0' and c <= '9')) break;
        }
        if (i == 0) return error.MissingUnit;
        const unit = goUnit(s[0..i]) orelse return error.InvalidUnit;
        s = s[i..];

        if (value > go_limit / unit) return error.Overflow;
        value *= unit;
        if (fraction > 0) {
            const float_fraction =
                @as(f64, @floatFromInt(fraction)) * (@as(f64, @floatFromInt(unit)) / scale);
            value += @intFromFloat(float_fraction);
            if (value > go_limit) return error.Overflow;
        }
        total += value;
        if (total > go_limit) return error.Overflow;
    }
    if (negative) return 0 -% total;
    if (total > go_limit - 1) return error.Overflow;
    return total;
}

const LeadingInt = struct { value: u64, rest: []const u8, overflow: bool };

fn goLeadingInt(s: []const u8) LeadingInt {
    var i: usize = 0;
    var value: u64 = 0;
    while (i < s.len) : (i += 1) {
        const c = s[i];
        if (c < '0' or c > '9') break;
        if (value > go_limit / 10) return .{ .value = 0, .rest = s[i..], .overflow = true };
        value = value * 10 + (c - '0');
        if (value > go_limit) return .{ .value = 0, .rest = s[i..], .overflow = true };
    }
    return .{ .value = value, .rest = s[i..], .overflow = false };
}

const LeadingFraction = struct { value: u64, scale: f64, rest: []const u8 };

fn goLeadingFraction(s: []const u8) LeadingFraction {
    var i: usize = 0;
    var value: u64 = 0;
    var scale: f64 = 1;
    var overflow = false;
    while (i < s.len) : (i += 1) {
        const c = s[i];
        if (c < '0' or c > '9') break;
        if (overflow) continue;
        if (value > (go_limit - 1) / 10) {
            overflow = true;
            continue;
        }
        const next = value * 10 + (c - '0');
        if (next > go_limit) {
            overflow = true;
            continue;
        }
        value = next;
        scale *= 10;
    }
    return .{ .value = value, .scale = scale, .rest = s[i..] };
}

fn goUnit(unit: []const u8) ?u64 {
    if (mem.eql(u8, unit, "ns")) return 1;
    if (mem.eql(u8, unit, "us") or mem.eql(u8, unit, "µs") or mem.eql(u8, unit, "μs"))
        return time.ns_per_us;
    if (mem.eql(u8, unit, "ms")) return time.ns_per_ms;
    if (mem.eql(u8, unit, "s")) return time.ns_per_s;
    if (mem.eql(u8, unit, "m")) return time.ns_per_min;
    if (mem.eql(u8, unit, "h")) return time.ns_per_hour;
    return null;
}

/// zirenv's `parseMs`, returning milliseconds like the original.
fn zirenvParseMs(text: []const u8) !u64 {
    const source = mem.trim(u8, text, " \t");
    if (mem.eql(u8, source, "0")) return 0;

    var total_ns: f64 = 0;
    var index: usize = 0;
    while (index < source.len) {
        const number_start = index;
        while (index < source.len and (ascii.isDigit(source[index]) or source[index] == '.')) {
            index += 1;
        }
        if (index == number_start) return error.InvalidDuration;
        const number = std.fmt.parseFloat(f64, source[number_start..index]) catch
            return error.InvalidDuration;
        if (!(number >= 0)) return error.InvalidDuration;

        const unit_start = index;
        while (index < source.len and !ascii.isDigit(source[index]) and source[index] != '.') {
            index += 1;
        }
        const scale: f64 = zirenvScale(source[unit_start..index]) orelse
            return error.InvalidDuration;
        total_ns += number * scale;
    }

    if (source.len == 0) return error.InvalidDuration;
    return @intFromFloat(total_ns / @as(f64, @floatFromInt(time.ns_per_ms)));
}

fn zirenvScale(unit: []const u8) ?f64 {
    if (mem.eql(u8, unit, "ns")) return 1;
    if (mem.eql(u8, unit, "us") or mem.eql(u8, unit, "µs") or mem.eql(u8, unit, "μs"))
        return time.ns_per_us;
    if (mem.eql(u8, unit, "ms")) return time.ns_per_ms;
    if (mem.eql(u8, unit, "s")) return time.ns_per_s;
    if (mem.eql(u8, unit, "m")) return 60 * @as(f64, time.ns_per_s);
    if (mem.eql(u8, unit, "h")) return 3600 * @as(f64, time.ns_per_s);
    return null;
}
