//! Networking extensions to `std.Io.net`.
//!
//! IPv4 addressing: a portless address and CIDR prefixes, plus the 6-byte
//! `Ip4Endpoint` (octets + port) for raw-fd callers and per-connection
//! records, following
//! `net.Ip4Address` and Go's `net/netip`. fd-level socket helpers live in
//! `posix`.

const std = @import("std");
const print = std.debug.print;
const Io = std.Io;
const net = Io.net;
const math = std.math;
const mem = std.mem;
const posix = std.posix;
const testing = std.testing;

const fmt = @import("fmt.zig");
const ip4_parse = @import("net/ip4.zig");

pub const Ip4Address = net.Ip4Address;
pub const Ip6Address = net.Ip6Address;
pub const IpAddress = net.IpAddress;

pub const Ip4 = struct {
    bytes: [4]u8,

    pub const unspecified: Ip4 = .{ .bytes = @splat(0) };

    pub const loopback: Ip4 = .{ .bytes = .{ 127, 0, 0, 1 } };

    pub const broadcast: Ip4 = .{ .bytes = .{ 255, 255, 255, 255 } };

    pub const ParseError = Ip4Address.ParseError;

    pub fn init(bytes: [4]u8) Ip4 {
        return .{ .bytes = bytes };
    }

    /// Parse dotted-quad notation, with `Ip4Address.parse` semantics:
    /// hostnames and IPv6 are parse errors, and non-canonical quads (leading
    /// zeros) are too.
    ///
    /// Canonical input takes the fast path in `net/ip4.zig`; everything it
    /// rejects is malformed or non-canonical and goes to `diagnose`, which
    /// names the error.
    pub fn parse(buf: []const u8) ParseError!Ip4 {
        return if (ip4_parse.parseFast(buf)) |bytes|
            .init(bytes)
        else
            diagnose(buf);
    }

    /// Names the error for text the fast path rejected. A one-off exhaustive
    /// run parsed all 2^32 canonical texts without a rejection, so reaching
    /// the success arm would be a fast-path bug, not a valid parse to return.
    fn diagnose(buf: []const u8) ParseError {
        _ = try Ip4Address.parse(buf, 0);
        unreachable;
    }

    /// Parses at compile time, reporting the offending string and error on
    /// failure. For literal-driven comptime tables, where `parse` +
    /// `catch unreachable` only says "reached unreachable code".
    pub fn parseComptime(comptime s: []const u8) Ip4 {
        return comptime Ip4.parse(s) catch |err|
            @compileError(@errorName(err) ++ " in: " ++ s);
    }

    /// Converts from an IPv4-mapped IPv6 address, or returns null.
    pub fn fromIp6(ip6: Ip6Address) ?Ip4 {
        return if (mem.eql(u8, ip6.bytes[0..12], &.{ 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0xff, 0xff }))
            init(ip6.bytes[12..].*)
        else
            null;
    }

    /// Given an `Ip4Address`, converts it to an `Ip4` stripping the port.
    pub fn fromIp4(ip4: Ip4Address) Ip4 {
        return init(ip4.bytes);
    }

    /// Given an `IpAddress`, converts it to an `Ip4` directly, or from an
    /// IPv4-mapped IPv6 address, or returns null.
    pub fn fromAny(addr: IpAddress) ?Ip4 {
        return switch (addr) {
            .ip4 => |ip4| fromIp4(ip4),
            .ip6 => |ip6| fromIp6(ip6),
        };
    }

    pub fn eql(a: Ip4, b: Ip4) bool {
        const a_int: u32 = @bitCast(a.bytes);
        const b_int: u32 = @bitCast(b.bytes);
        return a_int == b_int;
    }

    pub fn isUnspecified(self: Ip4) bool {
        return self.eql(.unspecified);
    }

    /// 127.0.0.0/8.
    pub fn isLoopback(self: Ip4) bool {
        return self.bytes[0] == 127;
    }

    /// RFC 1918: 10.0.0.0/8, 172.16.0.0/12, 192.168.0.0/16.
    pub fn isPrivate(self: Ip4) bool {
        return switch (self.bytes[0]) {
            10 => true,
            172 => (self.bytes[1] & 0xF0) == 0x10,
            192 => self.bytes[1] == 168,
            else => false,
        };
    }

    /// 224.0.0.0/4.
    pub fn isMulticast(self: Ip4) bool {
        return (self.bytes[0] & 0xF0) == 0xE0;
    }

    /// 169.254.0.0/16.
    pub fn isLinkLocalUnicast(self: Ip4) bool {
        return self.bytes[0] == 169 and self.bytes[1] == 254;
    }

    /// 224.0.0.0/24, RFC 4291 §2.7.1: the link-local multicast block. All
    /// such addresses are also isMulticast.
    pub fn isLinkLocalMulticast(self: Ip4) bool {
        return self.bytes[0] == 224 and self.bytes[1] == 0;
    }

    pub fn isBroadcast(self: Ip4) bool {
        return self.eql(.broadcast);
    }

    /// Matches Go netip: private and link-local addresses still count as
    /// global unicast — they are routable, just not on the public internet.
    pub fn isGlobalUnicast(self: Ip4) bool {
        return !self.isUnspecified() and !self.isLoopback() and
            !self.isBroadcast() and !self.isMulticast();
    }

    /// Dotted-quad numeric order: lexicographic octet order, endian-free.
    /// Follows the std convention of returning `math.Order`.
    pub fn order(self: Ip4, other: Ip4) math.Order {
        for (self.bytes, other.bytes) |a, b| {
            switch (math.order(a, b)) {
                .eq => continue,
                .lt => return .lt,
                .gt => return .gt,
            }
        }
        return .eq;
    }

    /// The next address in numeric order, or null past 255.255.255.255.
    pub fn next(self: Ip4) ?Ip4 {
        const value = mem.readInt(u32, &self.bytes, .big);
        if (value == math.maxInt(u32)) return null;
        var bytes: [4]u8 = undefined;
        mem.writeInt(u32, &bytes, value + 1, .big);
        return init(bytes);
    }

    /// The previous address in numeric order, or null before 0.0.0.0.
    pub fn prev(self: Ip4) ?Ip4 {
        const value = mem.readInt(u32, &self.bytes, .big);
        if (value == 0) return null;
        var bytes: [4]u8 = undefined;
        mem.writeInt(u32, &bytes, value - 1, .big);
        return init(bytes);
    }

    /// The prefix of `bits` bits with this address as its network address,
    /// masked to canonical form, like Go's `Addr.Prefix`.
    pub fn prefix(self: Ip4, bits: u8) error{BitsOutOfRange}!Prefix4 {
        if (bits > 32) return error.BitsOutOfRange;
        const p: Prefix4 = .init(self, bits);
        return p.masked();
    }

    /// Returns null unless `slice` is exactly 4 bytes, like Go's
    /// `AddrFromSlice`.
    pub fn fromSlice(slice: []const u8) ?Ip4 {
        if (slice.len != 4) return null;
        return init(slice[0..4].*);
    }

    pub fn withPort(self: Ip4, port: u16) Ip4Address {
        return .{ .bytes = self.bytes, .port = port };
    }

    pub fn format(self: Ip4, w: *Io.Writer) Io.Writer.Error!void {
        const o = &self.bytes;
        try w.print("{d}.{d}.{d}.{d}", .{ o[0], o[1], o[2], o[3] });
    }
};

test Ip4 {
    const addr: Ip4 = try .parse("10.1.2.3");
    try testing.expectEqual([4]u8{ 10, 1, 2, 3 }, addr.bytes);
    try testing.expectEqual(addr, Ip4.init(.{ 10, 1, 2, 3 }));
    try testing.expect(addr.eql(try .parse("10.1.2.3")));
    try testing.expect(!addr.eql(.unspecified));
    try testing.expect(Ip4.unspecified.isUnspecified());
    try testing.expect(Ip4.loopback.eql(try .parse("127.0.0.1")));

    // Parse errors mirror Ip4Address.ParseError.
    try testing.expectError(error.InvalidCharacter, Ip4.parse("host"));
    try testing.expectError(error.InvalidCharacter, Ip4.parse("::1"));
    try testing.expectError(error.Incomplete, Ip4.parse(""));
    try testing.expectError(error.NonCanonical, Ip4.parse("10.01.2.3"));

    // parseComptime folds to a constant in a literal table.
    const table = [_]Ip4{ .parseComptime("127.0.0.1"), .parseComptime("10.0.0.1") };
    try testing.expect(table[0].isLoopback());
    try testing.expect(table[1].isPrivate());

    // Classification, Go netip semantics: link-local multicast block.
    try testing.expect(Ip4.parseComptime("224.0.0.1").isLinkLocalMulticast());
    try testing.expect(!Ip4.parseComptime("225.0.0.1").isLinkLocalMulticast());
    try testing.expect(!Ip4.parseComptime("1.2.3.4").isLinkLocalMulticast());
    try testing.expect(!Ip4.parseComptime("169.254.0.1").isLinkLocalMulticast());

    // Conversions mirror Ip4Address: fromIp6 unwraps IPv4-mapped IPv6,
    // fromAny takes either arm of IpAddress.
    const mapped: Ip6Address = .fromIp4(.{ .bytes = addr.bytes, .port = 0 });
    try testing.expect(Ip4.fromIp6(mapped).?.eql(addr));
    try testing.expect(Ip4.fromAny(.{ .ip4 = .{ .bytes = addr.bytes, .port = 0 } }).?.eql(addr));
    try testing.expect(Ip4.fromAny(.{ .ip6 = mapped }).?.eql(addr));
    try testing.expect(Ip4.fromIp6(.loopback(0)) == null);

    // Classification, matching Go netip semantics.
    try testing.expect(Ip4.parseComptime("127.0.0.1").isLoopback());
    try testing.expect(!Ip4.parseComptime("126.255.255.255").isLoopback());
    try testing.expect(Ip4.parseComptime("10.0.0.1").isPrivate());
    try testing.expect(Ip4.parseComptime("172.31.255.1").isPrivate());
    try testing.expect(!Ip4.parseComptime("172.32.0.1").isPrivate());
    try testing.expect(Ip4.parseComptime("192.168.0.1").isPrivate());
    try testing.expect(!Ip4.parseComptime("192.169.0.1").isPrivate());
    try testing.expect(Ip4.parseComptime("224.0.0.1").isMulticast());
    try testing.expect(Ip4.parseComptime("239.255.255.255").isMulticast());
    try testing.expect(!Ip4.parseComptime("240.0.0.1").isMulticast());
    try testing.expect(Ip4.parseComptime("169.254.0.1").isLinkLocalUnicast());
    try testing.expect(!Ip4.parseComptime("169.253.0.1").isLinkLocalUnicast());
    try testing.expect(Ip4.parseComptime("255.255.255.255").isBroadcast());
    try testing.expect(Ip4.parseComptime("8.8.8.8").isGlobalUnicast());
    // Private addresses are global unicast, matching Go.
    try testing.expect(Ip4.parseComptime("10.1.2.3").isGlobalUnicast());
    try testing.expect(!Ip4.parseComptime("127.0.0.1").isGlobalUnicast());
    try testing.expect(!Ip4.unspecified.isGlobalUnicast());

    // Ordering: lexicographic octet order is numeric order.
    try testing.expect(Ip4.parseComptime("10.0.0.2").order(.parseComptime("10.0.0.3")) == .lt);
    try testing.expect(Ip4.parseComptime("10.0.0.3").order(.parseComptime("10.0.0.2")) == .gt);
    try testing.expect(addr.order(try .parse("10.1.2.3")) == .eq);
    try testing.expect(Ip4.parseComptime("10.0.0.255").order(.parseComptime("10.0.1.0")) == .lt);
    try testing.expect(Ip4.parseComptime("2.0.0.0").order(.parseComptime("10.0.0.0")) == .lt);

    // Arithmetic.
    try testing.expectEqual(Ip4.parseComptime("10.0.0.2"), Ip4.parseComptime("10.0.0.1").next());
    // Octet carry.
    try testing.expectEqual(Ip4.parseComptime("10.0.1.0"), Ip4.parseComptime("10.0.0.255").next());
    try testing.expect(Ip4.broadcast.next() == null);
    try testing.expectEqual(Ip4.parseComptime("10.0.0.1"), Ip4.parseComptime("10.0.0.2").prev());
    try testing.expect(Ip4.unspecified.prev() == null);

    // fromSlice.
    try testing.expectEqual(addr, Ip4.fromSlice(&.{ 10, 1, 2, 3 }));
    try testing.expect(Ip4.fromSlice(&.{ 10, 1, 2 }) == null);

    const with_port = addr.withPort(5432);
    try testing.expectEqual([4]u8{ 10, 1, 2, 3 }, with_port.bytes);
    try testing.expectEqual(@as(u16, 5432), with_port.port);

    var buf: [32]u8 = undefined;
    const formatted = try mem.print(&buf, "{f}", .{addr});
    try testing.expectEqualStrings("10.1.2.3", formatted);
}

/// Every input either parses to the same octets as std or fails with the
/// same error. The fast path falls back to std for errors, so this pins the
/// boundary between the two.
fn expectIp4MatchesStd(text: []const u8) !void {
    // The fast path must accept every canonical input, not lean on the std
    // fallback, so a rejection here would hide behind a correct parse.
    if (Ip4Address.parse(text, 0)) |want| {
        const fast = ip4_parse.parseFast(text) orelse {
            print("fast path rejected valid {s}\n", .{text});
            return error.TestUnexpectedResult;
        };
        try testing.expectEqual(want.bytes, fast);
    } else |_| {
        if (ip4_parse.parseFast(text)) |fast| {
            print("fast path accepted invalid {s} as {any}\n", .{ text, fast });
            return error.TestUnexpectedResult;
        }
    }

    if (Ip4Address.parse(text, 0)) |want| {
        const got = Ip4.parse(text) catch |err| {
            print("Ip4.parse({s}) failed with {s}, std parsed {any}\n", .{
                text, @errorName(err), want.bytes,
            });
            return error.TestUnexpectedResult;
        };
        try testing.expectEqual(want.bytes, got.bytes);
    } else |want_err| {
        if (Ip4.parse(text)) |got| {
            print("Ip4.parse({s}) accepted {any}, std failed with {s}\n", .{
                text, got.bytes, @errorName(want_err),
            });
            return error.TestUnexpectedResult;
        } else |got_err| {
            try testing.expectEqual(want_err, got_err);
        }
    }
}

test "Ip4.parse fast path matches std" {
    // Every octet value in every position.
    var v: u16 = 0;
    while (v <= 255) : (v += 1) {
        var buf: [32]u8 = undefined;
        try expectIp4MatchesStd(try mem.print(&buf, "{d}.0.0.0", .{v}));
        try expectIp4MatchesStd(try mem.print(&buf, "0.{d}.0.0", .{v}));
        try expectIp4MatchesStd(try mem.print(&buf, "0.0.{d}.0", .{v}));
        try expectIp4MatchesStd(try mem.print(&buf, "0.0.0.{d}", .{v}));
        try expectIp4MatchesStd(try mem.print(&buf, "{d}.255.0.1", .{v}));
        try expectIp4MatchesStd(try mem.print(&buf, "255.{d}.255.0", .{v}));
        try expectIp4MatchesStd(try mem.print(&buf, "0.255.{d}.255", .{v}));
        try expectIp4MatchesStd(try mem.print(&buf, "255.0.255.{d}", .{v}));
    }

    // Valid quads across the length space, each byte mutated to the values
    // that most often trip a parser.
    const mutation = [_]u8{ '0', '1', '9', '.', 'a', ' ', 0, 0xFF };
    var a: u16 = 0;
    while (a <= 255) : (a += 51) {
        var b: u16 = 0;
        while (b <= 255) : (b += 51) {
            var c: u16 = 0;
            while (c <= 255) : (c += 51) {
                var d: u16 = 0;
                while (d <= 255) : (d += 51) {
                    var buf: [32]u8 = undefined;
                    const text = try mem.print(&buf, "{d}.{d}.{d}.{d}", .{ a, b, c, d });
                    try expectIp4MatchesStd(text);
                    var copy: [32]u8 = undefined;
                    @memcpy(copy[0..text.len], text);
                    for (0..text.len) |i| {
                        const original = copy[i];
                        for (mutation) |byte| {
                            copy[i] = byte;
                            try expectIp4MatchesStd(copy[0..text.len]);
                        }
                        copy[i] = original;
                    }
                }
            }
        }
    }

    // Shapes and edge cases std distinguishes: missing dots, extra dots,
    // trailing junk, overflow, leading zeros, and the length bounds.
    try expectIp4MatchesStd("");
    try expectIp4MatchesStd(".");
    try expectIp4MatchesStd("..");
    try expectIp4MatchesStd("...");
    try expectIp4MatchesStd("....");
    try expectIp4MatchesStd("1.2.3.4");
    try expectIp4MatchesStd("1.2.3.4.");
    try expectIp4MatchesStd("1.2.3.4.5");
    try expectIp4MatchesStd("1.2.3");
    try expectIp4MatchesStd("1.2");
    try expectIp4MatchesStd("1");
    try expectIp4MatchesStd("1234.1.1.1");
    try expectIp4MatchesStd("1.2345.1.1");
    try expectIp4MatchesStd("1.1.1.1234");
    try expectIp4MatchesStd("01.2.3.4");
    try expectIp4MatchesStd("1.02.3.4");
    try expectIp4MatchesStd("1.2.03.4");
    try expectIp4MatchesStd("1.2.3.04");
    try expectIp4MatchesStd("00.0.0.0");
    try expectIp4MatchesStd("0.0.0.0");
    try expectIp4MatchesStd("0.00.0.0");
    try expectIp4MatchesStd("1.1.1.00");
    try expectIp4MatchesStd("256.0.0.0");
    try expectIp4MatchesStd("0.256.0.0");
    try expectIp4MatchesStd("0.0.256.0");
    try expectIp4MatchesStd("0.0.0.256");
    try expectIp4MatchesStd("255.255.255.255");
    try expectIp4MatchesStd("999.999.999.999");
    try expectIp4MatchesStd("1.2.3. 4");
    try expectIp4MatchesStd(" 1.2.3.4");
    try expectIp4MatchesStd("1.2.3.4 ");
    try expectIp4MatchesStd("1.2.3.+4");
    try expectIp4MatchesStd("1.2.3.-4");
    try expectIp4MatchesStd("1.2.3.4\n");
    try expectIp4MatchesStd("1.2.3.4x");
    try expectIp4MatchesStd("1.2.3.4\x00");
    try expectIp4MatchesStd("1.2.3.4/24");
    try expectIp4MatchesStd("::1");
    try expectIp4MatchesStd("1.2.3.4:80");
    try expectIp4MatchesStd("host");
    try expectIp4MatchesStd("1.2.3.4\xff");
    try expectIp4MatchesStd(".1.2.3.4");
    try expectIp4MatchesStd("1..2.3.4");
    try expectIp4MatchesStd("1.2..3.4");
    try expectIp4MatchesStd("1.2.3..4");
    try expectIp4MatchesStd("..1.2.3.4");
    try expectIp4MatchesStd("1...2.3");
    try expectIp4MatchesStd("1.2.3.4..");
    try expectIp4MatchesStd("1.2.3.4.5.6");
    try expectIp4MatchesStd(".1.2.3");
    try expectIp4MatchesStd("1.2.3.");
    try expectIp4MatchesStd("1..2..3");
    try expectIp4MatchesStd("1.2.3.4a");
    try expectIp4MatchesStd("a1.2.3.4");
}

test "fuzz: Ip4.parse matches std" {
    try testing.fuzz({}, fuzzIp4, .{
        .corpus = &.{
            "0.0.0.0",
            "255.255.255.255",
            "01.2.3.4",
            "1.2.3.256",
            "1.2.3",
            "1.2.3.4.5",
            "1..2.3.4",
            "1.2.3.4\n",
        },
    });
}

fn fuzzIp4(_: void, smith: *testing.Smith) anyerror!void {
    var bytes: [24]u8 = undefined;
    smith.bytes(&bytes);
    const len = bytes[0] % 20;
    try expectIp4MatchesStd(bytes[1..][0..len]);

    const alphabet = "0123456789.";
    for (bytes[1..][0..len]) |*byte| byte.* = alphabet[byte.* % alphabet.len];
    try expectIp4MatchesStd(bytes[1..][0..len]);
}

/// IPv4 CIDR prefix: an `Ip4` network address plus a prefix length in bits.
/// IPv6 prefixes are parse errors: a caller that needs dual-stack matching
/// composes two prefixes itself.
pub const Prefix4 = struct {
    addr: Ip4,
    bits: u8,

    pub const ParseError = Ip4.ParseError || error{
        /// No '/' in the input.
        NoSlash,
        /// The bits field was empty, non-canonical, or not a plain integer.
        InvalidBits,
        /// The prefix length exceeds 32.
        BitsOutOfRange,
    };

    pub fn init(addr: Ip4, bits: u8) Prefix4 {
        return .{ .addr = addr, .bits = bits };
    }

    pub fn parse(s: []const u8) ParseError!Prefix4 {
        const addr_str, const bits_str = mem.cutScalar(u8, s, '/') orelse
            return error.NoSlash;
        // Address first, like Go netip: an IPv6 string reports the address
        // error, not the bits error its /128 would produce under v4 rules.
        const addr: Ip4 = try .parse(addr_str);
        // Canonical CIDR bits, like Go netip: leading zeros are a parse
        // error (InvalidBits via atoi), and "/0" alone is valid. Empty bits
        // and non-digits also fail inside atoi.
        const bits = fmt.atoiWith(u8, bits_str, .{ .leading_zeros = .reject }) catch
            return error.InvalidBits;
        if (bits > 32) return error.BitsOutOfRange;
        return init(addr, bits);
    }

    /// Parses at compile time, reporting the offending string and error on
    /// failure, like `Ip4.parseComptime`.
    pub fn parseComptime(comptime s: []const u8) Prefix4 {
        return comptime Prefix4.parse(s) catch |err|
            @compileError(@errorName(err) ++ " in: " ++ s);
    }

    /// Containment by octet-prefix compare: whole octets match exactly, then
    /// the leading bits of the next octet are masked. No endian conversion.
    pub fn contains(self: Prefix4, ip: Ip4) bool {
        const whole = self.bits / 8;
        const rem = self.bits % 8;
        if (whole > 0 and !mem.eql(u8, self.addr.bytes[0..whole], ip.bytes[0..whole])) {
            return false;
        }
        if (rem == 0) return true;
        // rem is 1..7 here, so the shift amount is 1..7 and fits u3.
        const mask: u8 = @as(u8, 0xFF) << @intCast(8 - rem);
        return (self.addr.bytes[whole] & mask) == (ip.bytes[whole] & mask);
    }

    /// The canonical form with host bits zeroed, like Go's `Prefix.Masked`.
    pub fn masked(self: Prefix4) Prefix4 {
        var out = self;
        const whole = self.bits / 8;
        const rem = self.bits % 8;
        if (rem == 0) {
            @memset(out.addr.bytes[whole..], 0);
        } else {
            const mask: u8 = @as(u8, 0xFF) << @intCast(8 - rem);
            out.addr.bytes[whole] &= mask;
            @memset(out.addr.bytes[whole + 1 ..], 0);
        }
        return out;
    }

    /// Whether the two prefixes cover at least one common address: one
    /// contains the other's network address.
    pub fn overlaps(self: Prefix4, other: Prefix4) bool {
        return self.contains(other.addr) or other.contains(self.addr);
    }

    /// Whether the prefix contains exactly one address: 32 bits.
    pub fn isSingleIp(self: Prefix4) bool {
        return self.bits == 32;
    }

    pub fn format(self: Prefix4, w: *Io.Writer) Io.Writer.Error!void {
        try self.addr.format(w);
        try w.print("/{d}", .{self.bits});
    }
};

test Prefix4 {
    const p8: Prefix4 = try .parse("10.0.0.0/8");
    try testing.expect(p8.contains(.parseComptime("10.255.0.1")));
    try testing.expect(!p8.contains(.parseComptime("11.0.0.1")));

    // Non-octet-aligned prefix length: exercises the masked partial octet.
    const p20: Prefix4 = try .parse("10.1.16.0/20");
    try testing.expect(p20.contains(.parseComptime("10.1.31.255")));
    try testing.expect(!p20.contains(.parseComptime("10.1.32.0")));

    const p32: Prefix4 = try .parse("1.2.3.4/32");
    try testing.expect(p32.contains(.parseComptime("1.2.3.4")));
    try testing.expect(!p32.contains(.parseComptime("1.2.3.5")));

    const p0: Prefix4 = try .parse("0.0.0.0/0");
    try testing.expect(p0.contains(.parseComptime("255.255.255.255")));

    try testing.expectError(error.NoSlash, Prefix4.parse("10.0.0.0"));
    try testing.expectError(error.BitsOutOfRange, Prefix4.parse("10.0.0.0/33"));
    // IPv6 is unsupported end to end: the address errors pass through.
    try testing.expectError(error.InvalidCharacter, Prefix4.parse("::1/128"));
    // "2001" overflows a u8 octet; "::1" is a non-digit: both pass
    // through from the address parser.
    try testing.expectError(error.Overflow, Prefix4.parse("2001:db8::/32"));
    try testing.expectError(error.InvalidCharacter, Prefix4.parse("bogus/8"));
    try testing.expectError(error.InvalidBits, Prefix4.parse("10.0.0.0/"));

    // Bits parse via fmt.atoi: signs, whitespace, and underscores are
    // rejected where std.fmt.parseInt accepted them.
    try testing.expectError(error.InvalidBits, Prefix4.parse("10.0.0.0/+8"));
    try testing.expectError(error.InvalidBits, Prefix4.parse("10.0.0.0/-8"));
    try testing.expectError(error.InvalidBits, Prefix4.parse("10.0.0.0/ 8"));
    try testing.expectError(error.InvalidBits, Prefix4.parse("10.0.0.0/1_6"));
    try testing.expectError(error.InvalidBits, Prefix4.parse("10.0.0.0/256"));
    // Leading zeros in bits are non-canonical, matching Go netip; "/0" alone
    // is valid.
    try testing.expectError(error.InvalidBits, Prefix4.parse("10.0.0.0/08"));
    try testing.expectError(error.InvalidBits, Prefix4.parse("10.0.0.0/00"));
    try testing.expectError(error.InvalidBits, Prefix4.parse("0.0.0.0/032"));
    const all: Prefix4 = try .parse("0.0.0.0/0");
    try testing.expect(all.contains(.parseComptime("255.255.255.255")));

    // masked: host bits zeroed to canonical form.
    try testing.expectEqual(
        try Prefix4.parse("10.1.0.0/20"),
        (try Prefix4.parse("10.1.2.3/20")).masked(),
    );
    try testing.expectEqual(p32, (try Prefix4.parse("1.2.3.4/32")).masked());
    try testing.expectEqual(p0, (try Prefix4.parse("255.255.255.255/0")).masked());

    // overlaps.
    try testing.expect(p8.overlaps(try Prefix4.parse("10.1.0.0/16")));
    try testing.expect((try Prefix4.parse("10.1.0.0/16")).overlaps(p8));
    try testing.expect(!p8.overlaps(try Prefix4.parse("11.0.0.0/8")));
    try testing.expect(p20.overlaps(p20));

    // addr.prefix(bits).
    const from_addr = try Ip4.parseComptime("10.1.2.3").prefix(20);
    try testing.expectEqual(try Prefix4.parse("10.1.0.0/20"), from_addr);
    try testing.expectError(error.BitsOutOfRange, Ip4.parseComptime("10.0.0.1").prefix(33));
}

/// IPv4 address as octets + port — 6 bytes, the same layout as
/// `std.Io.net.Ip4Address`, and small enough for a per-connection record.
/// The type exists because std's cannot be extended, and `toSockaddrIn`
/// needs a receiver: the kernel struct that `bind(2)` and `connect(2)`
/// take, port in network order. `fromSockaddrIn` converts one back, for the
/// struct a kernel call filled. The rest is the conversions and port
/// helpers around it.
pub const Ip4Endpoint = struct {
    bytes: [4]u8,
    port: u16,

    pub fn init(bytes: [4]u8, port: u16) Ip4Endpoint {
        return .{ .bytes = bytes, .port = port };
    }

    /// Parse the address part from dotted-quad notation; the port rides
    /// along, not from the string. `HostPort.parse` splits config text that
    /// carries both.
    pub fn parse(buf: []const u8, port: u16) Ip4.ParseError!Ip4Endpoint {
        return .{ .bytes = (try Ip4.parse(buf)).bytes, .port = port };
    }

    pub fn withPort(self: Ip4Endpoint, port: u16) Ip4Endpoint {
        return .{ .bytes = self.bytes, .port = port };
    }

    pub fn toIp4(self: Ip4Endpoint) Ip4 {
        return .{ .bytes = self.bytes };
    }

    pub fn toStd(self: Ip4Endpoint) Ip4Address {
        return .{ .bytes = self.bytes, .port = self.port };
    }

    pub fn fromStd(addr: Ip4Address) Ip4Endpoint {
        return .{ .bytes = addr.bytes, .port = addr.port };
    }

    /// The kernel struct, port in network order: what `bind(2)` and
    /// `connect(2)` take.
    pub fn toSockaddrIn(self: Ip4Endpoint) posix.sockaddr.in {
        return .{
            .port = mem.nativeToBig(u16, self.port),
            .addr = @bitCast(self.bytes),
        };
    }

    /// The endpoint a kernel `sockaddr.in` names, the inverse of
    /// `toSockaddrIn`: the port arrives in network order and the address as
    /// one big-endian word. The `family` field is not checked; the caller
    /// picks the type.
    pub fn fromSockaddrIn(addr: posix.sockaddr.in) Ip4Endpoint {
        return .{
            .bytes = @bitCast(addr.addr),
            .port = mem.bigToNative(u16, addr.port),
        };
    }

    pub fn format(self: Ip4Endpoint, w: *Io.Writer) Io.Writer.Error!void {
        const o = &self.bytes;
        try w.print("{d}.{d}.{d}.{d}:{d}", .{ o[0], o[1], o[2], o[3], self.port });
    }
};

/// A host and port split from config text.
///
/// The bracket and colon rules follow Go's `net.SplitHostPort`. The config
/// policy is added here: a default port, a numeric `u16`, and no empty host,
/// empty port, or port 0. The host is not validated as a name or an address;
/// that stays the caller's policy.
pub const HostPort = struct {
    host: []const u8,
    port: u16,

    pub const Error = error{
        /// The text before the port is empty.
        EmptyHost,
        /// A colon is present and the port text is empty.
        EmptyPort,
        /// The port is not a decimal value in 1..65535.
        InvalidPort,
        /// An unbracketed host contains more than one colon.
        UnbracketedIpv6,
        /// A bracketed host has no closing `]`, or text after `]` that is not
        /// a colon.
        InvalidBrackets,
    };

    /// Split `text` into a host and a port. The text may be `host`,
    /// `host:port`, `[host]`, or `[host]:port`. A missing port takes
    /// `default_port`.
    ///
    /// Brackets are removed from the returned host.
    pub fn parse(text: []const u8, default_port: u16) Error!HostPort {
        if (text.len == 0) return error.EmptyHost;

        if (text[0] == '[') {
            const close = mem.findScalar(u8, text, ']') orelse
                return error.InvalidBrackets;
            const host = text[1..close];
            if (host.len == 0) return error.EmptyHost;
            if (close + 1 == text.len) return .{ .host = host, .port = default_port };
            if (text[close + 1] != ':') return error.InvalidBrackets;
            return .{ .host = host, .port = try parsePort(text[close + 2 ..]) };
        }

        const colon = mem.findScalarLast(u8, text, ':') orelse
            return .{ .host = text, .port = default_port };
        const host = text[0..colon];
        if (host.len == 0) return error.EmptyHost;
        // A second colon in the host means an IPv6 address without brackets,
        // where the port separator is ambiguous.
        if (mem.findScalar(u8, host, ':') != null) return error.UnbracketedIpv6;
        return .{ .host = host, .port = try parsePort(text[colon + 1 ..]) };
    }

    fn parsePort(text: []const u8) Error!u16 {
        if (text.len == 0) return error.EmptyPort;
        for (text) |byte| {
            if (!std.ascii.isDigit(byte)) return error.InvalidPort;
        }
        const port = std.fmt.parseInt(u16, text, 10) catch return error.InvalidPort;
        if (port == 0) return error.InvalidPort;
        return port;
    }
};

test Ip4Endpoint {
    try testing.expectEqual(@as(usize, 6), @sizeOf(Ip4Endpoint));
    try testing.expectEqual(@as(usize, 2), @alignOf(Ip4Endpoint));

    const loopback: Ip4Endpoint = .init(.{ 127, 0, 0, 1 }, 5432);
    try testing.expectEqual(@as(u16, 5432), loopback.port);

    const parsed: Ip4Endpoint = try .parse("10.1.2.3", 6666);
    try testing.expectEqualSlices(u8, &.{ 10, 1, 2, 3 }, &parsed.bytes);

    // Std round trips both directions.
    const std_addr = parsed.toStd();
    try testing.expectEqualSlices(u8, &parsed.bytes, &std_addr.bytes);
    try testing.expectEqual(parsed.port, std_addr.port);
    try testing.expectEqualSlices(
        u8,
        &parsed.bytes,
        &Ip4Endpoint.fromStd(std_addr).bytes,
    );

    // The sockaddr: port network-endian, octets in place, and the
    // conversion back recovers the endpoint.
    const in = parsed.toSockaddrIn();
    try testing.expectEqual(mem.nativeToBig(u16, 6666), in.port);
    try testing.expectEqualSlices(u8, &parsed.bytes, mem.asBytes(&in.addr));
    try testing.expectEqual(parsed, Ip4Endpoint.fromSockaddrIn(in));

    // toIp4 drops the port; withPort replaces it.
    try testing.expect(parsed.toIp4().eql(Ip4.parseComptime("10.1.2.3")));
    try testing.expectEqual(@as(u16, 7777), parsed.withPort(7777).port);

    var buf: [32]u8 = undefined;
    const formatted = try mem.print(&buf, "{f}", .{loopback});
    try testing.expectEqualStrings("127.0.0.1:5432", formatted);
}

test HostPort {
    // A default port when the text has none.
    const defaulted: HostPort = try .parse("example.com", 53);
    try testing.expectEqualStrings("example.com", defaulted.host);
    try testing.expectEqual(@as(u16, 53), defaulted.port);

    // An explicit port.
    const explicit: HostPort = try .parse("10.0.0.1:853", 53);
    try testing.expectEqualStrings("10.0.0.1", explicit.host);
    try testing.expectEqual(@as(u16, 853), explicit.port);

    // Bracketed IPv6, with and without a port.
    const bracket_default: HostPort = try .parse("[::1]", 53);
    try testing.expectEqualStrings("::1", bracket_default.host);
    try testing.expectEqual(@as(u16, 53), bracket_default.port);
    const bracket_port: HostPort = try .parse("[2001:db8::1]:853", 53);
    try testing.expectEqualStrings("2001:db8::1", bracket_port.host);
    try testing.expectEqual(@as(u16, 853), bracket_port.port);

    // Unbracketed IPv6 is ambiguous.
    try testing.expectError(error.UnbracketedIpv6, HostPort.parse("::1", 53));
    try testing.expectError(error.UnbracketedIpv6, HostPort.parse("1:2:3", 53));

    // Empty and invalid ports.
    try testing.expectError(error.EmptyPort, HostPort.parse("[::1]:", 53));
    try testing.expectError(error.EmptyPort, HostPort.parse("example.com:", 53));
    try testing.expectError(error.InvalidPort, HostPort.parse("1.2.3.4:0", 53));
    try testing.expectError(error.InvalidPort, HostPort.parse("1.2.3.4:65536", 53));
    try testing.expectError(error.InvalidPort, HostPort.parse("1.2.3.4:-1", 53));

    // Empty hosts and malformed brackets.
    try testing.expectError(error.EmptyHost, HostPort.parse("", 53));
    try testing.expectError(error.EmptyHost, HostPort.parse(":53", 53));
    try testing.expectError(error.EmptyHost, HostPort.parse("[]:53", 53));
    try testing.expectError(error.InvalidBrackets, HostPort.parse("[::1", 53));
    try testing.expectError(error.InvalidBrackets, HostPort.parse("[::1]x", 53));
}
