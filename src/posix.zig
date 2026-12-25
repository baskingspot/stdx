//! POSIX extensions to `std.posix`.
//!
//! Socket address queries by fd, returning a typed `net.Ip4Address`. std's
//! `posix.getpeername` fills a caller-supplied `sockaddr`, and `std` has no
//! `posix.getsockname`. For callers that own raw socket handles (io_uring
//! data paths); code holding an `Io.net.Socket` should prefer the typed APIs
//! instead.
//!
//! `OptionalFd` packs an absent descriptor into `-1`, avoiding the tag and
//! padding of Zig's optional descriptor. It carries no ownership or close policy.
//!
//! `setsockopt`/`getsockopt` decode errno over the raw calls, mapping EINVAL
//! to `error.InvalidOptionValue` — std's own wrappers map it to `unreachable`,
//! which no caller setting options from configuration can survive.
//!
//! `fillRandom` asks the OS source for fresh bytes with no per-thread state,
//! and `clockNs`, `monotonicNs`, and `wallSec` read clocks without an `Io`.

const std = @import("std");
const assert = std.debug.assert;
const mem = std.mem;
const linux = std.os.linux;
const posix = std.posix;
const testing = std.testing;
const builtin = @import("builtin");

/// An optional POSIX descriptor in one four-byte word. `-1` is `.none`.
/// Descriptor zero is a valid descriptor.
pub const OptionalFd = struct {
    fd: posix.fd_t,

    pub const none: OptionalFd = .{ .fd = -1 };

    /// Encode a descriptor, or `.none` from null. This does not duplicate the
    /// descriptor. The supplied descriptor must be nonnegative.
    pub fn init(fd: ?posix.fd_t) OptionalFd {
        const descriptor = fd orelse return .none;
        assert(descriptor >= 0);
        return .{ .fd = descriptor };
    }

    /// Return the descriptor, or null for `.none`.
    pub inline fn get(self: OptionalFd) ?posix.fd_t {
        if (self.fd == -1) return null;
        assert(self.fd >= 0);
        return self.fd;
    }
};
const Io = std.Io;
const net = Io.net;

pub const GetSockNameError =
    posix.GetSockNameError ||
    posix.UnexpectedError ||
    error{AddressFamilyNotSupported};

/// Peer address of a connected socket, by fd. `error.SocketUnconnected`
/// covers ENOTCONN — std's `posix.getpeername` does the conversion, so
/// this wrapper does not decode errno by hand.
pub fn getpeername(fd: posix.socket_t) GetSockNameError!net.Ip4Address {
    var in: posix.sockaddr.in = undefined;
    var len: posix.socklen_t = @sizeOf(posix.sockaddr.in);
    try posix.getpeername(fd, @ptrCast(&in), &len);
    return fromSockAddrIn(&in, len);
}

/// Local address of a socket, by fd. The port is the bound (possibly
/// ephemeral) port, which is how a caller recovers the real port after
/// binding to port 0.
///
/// std wraps `getpeername` but not `getsockname`, so this decodes errno over
/// the raw call.
pub fn getsockname(fd: posix.socket_t) GetSockNameError!net.Ip4Address {
    var in: posix.sockaddr.in = undefined;
    var len: posix.socklen_t = @sizeOf(posix.sockaddr.in);
    return switch (posix.errno(posix.system.getsockname(fd, @ptrCast(&in), &len))) {
        .SUCCESS => fromSockAddrIn(&in, len),
        else => |err| posix.unexpectedErrno(err),
    };
}

fn fromSockAddrIn(
    in: *const posix.sockaddr.in,
    len: posix.socklen_t,
) GetSockNameError!net.Ip4Address {
    // Matches the conversion in std's Io.Threaded: port is network-endian in
    // the sockaddr and native-endian in net.Ip4Address.
    if (in.family != posix.AF.INET) return error.AddressFamilyNotSupported;
    assert(len >= @sizeOf(posix.sockaddr.in));
    return .{
        .port = mem.bigToNative(u16, in.port),
        .bytes = @bitCast(in.addr),
    };
}

pub const SetSockOptError =
    posix.UnexpectedError ||
    error{
        /// The level/name/value combination is not one the kernel
        /// accepts: a real runtime condition for config-derived option
        /// values. std's own `posix.setsockopt` maps EINVAL to
        /// `unreachable`, which is why callers that set options from
        /// configuration hand-decode errno over the raw call instead.
        InvalidOptionValue,
        /// `SO_RCVTIMEO`/`SO_SNDTIMEO` with a timeout the kernel rejects.
        TimeoutTooBig,
        SystemResources,
        PermissionDenied,
        OperationNotSupported,
    };

/// Set a one-`c_int` socket option, decoding errno over the raw call.
pub fn setsockopt(
    fd: posix.socket_t,
    level: i32,
    optname: u32,
    opt: c_int,
) SetSockOptError!void {
    const optval = mem.toBytes(opt);
    return switch (posix.errno(posix.system.setsockopt(
        fd,
        level,
        optname,
        &optval,
        @sizeOf(c_int),
    ))) {
        .SUCCESS => {},
        .BADF => unreachable, // always a race condition
        .NOTSOCK => unreachable, // always a race condition
        .FAULT => unreachable,
        .INVAL => error.InvalidOptionValue,
        .DOM => error.TimeoutTooBig,
        .NOPROTOOPT => error.InvalidOptionValue,
        .NOMEM, .NOBUFS => error.SystemResources,
        .PERM => error.PermissionDenied,
        .OPNOTSUPP => error.OperationNotSupported,
        else => |err| posix.unexpectedErrno(err),
    };
}

/// Read a one-`c_int` socket option, e.g. `SO.ERROR` probes.
pub fn getsockopt(fd: posix.socket_t, level: i32, optname: u32) SetSockOptError!c_int {
    var value: c_int = undefined;
    var len: posix.socklen_t = @sizeOf(c_int);
    return switch (posix.errno(posix.system.getsockopt(
        fd,
        level,
        optname,
        @ptrCast(&value),
        &len,
    ))) {
        .SUCCESS => value,
        .BADF => unreachable, // always a race condition
        .NOTSOCK => unreachable, // always a race condition
        .FAULT => unreachable,
        .INVAL => error.InvalidOptionValue,
        .NOPROTOOPT => error.InvalidOptionValue,
        .NOMEM, .NOBUFS => error.SystemResources,
        .PERM => error.PermissionDenied,
        .OPNOTSUPP => error.OperationNotSupported,
        else => |err| posix.unexpectedErrno(err),
    };
}

/// Read `clock` into nanoseconds. Uses libc's `clock_gettime` when libc is
/// linked, so a C `main` gets the vDSO on Linux; without libc, Linux falls
/// back to the raw syscall. Other targets call libc's `clock_gettime`.
/// Returns 0 when the clock read fails.
pub fn clockNs(clock: posix.CLOCK) i64 {
    var ts: posix.timespec = undefined;
    switch (builtin.os.tag) {
        .linux => {
            if (builtin.link_libc) {
                if (std.c.clock_gettime(clock, &ts) != 0) return 0;
            } else {
                if (linux.errno(linux.clock_gettime(clock, &ts)) != .SUCCESS) return 0;
            }
        },
        else => {
            if (std.c.clock_gettime(clock, &ts) != 0) return 0;
        },
    }
    return @as(i64, @intCast(ts.sec)) * std.time.ns_per_s + @as(i64, @intCast(ts.nsec));
}

/// The monotonic clock in nanoseconds, or 0 when the read fails.
pub fn monotonicNs() i64 {
    return clockNs(.MONOTONIC);
}

/// Wall-clock seconds since the Unix epoch, or 0 when the read fails.
pub fn wallSec() i64 {
    return @divFloor(clockNs(.REALTIME), std.time.ns_per_s);
}

/// The errors `fillRandom` returns.
pub const FillRandomError = error{
    /// The platform has no usable OS source, or the source call failed.
    RandomUnavailable,
};

/// Fill `buf` from the operating system CSPRNG directly.
///
/// Every call asks the kernel or libc source for fresh bytes; it does not
/// keep a generator per thread, so a forked child cannot repeat bytes its
/// parent produced. A source that cannot provide bytes returns
/// `error.RandomUnavailable`. An empty buffer does nothing.
pub fn fillRandom(buf: []u8) FillRandomError!void {
    if (buf.len == 0) return;
    switch (builtin.os.tag) {
        .linux => {
            var rest = buf;
            while (rest.len != 0) {
                const rc = linux.getrandom(rest.ptr, rest.len, 0);
                switch (linux.errno(rc)) {
                    .SUCCESS => {
                        if (rc == 0) return error.RandomUnavailable;
                        rest = rest[@intCast(rc)..];
                    },
                    .INTR => {},
                    else => return error.RandomUnavailable,
                }
            }
        },
        else => {
            if (comptime @TypeOf(std.c.arc4random_buf) != void) {
                std.c.arc4random_buf(buf.ptr, buf.len);
            } else {
                return error.RandomUnavailable;
            }
        },
    }
}

test OptionalFd {
    try testing.expectEqual(@as(usize, 4), @sizeOf(OptionalFd));
    try testing.expectEqual(@as(usize, 4), @alignOf(OptionalFd));
    try testing.expectEqual(@as(?posix.fd_t, null), OptionalFd.none.get());

    for ([_]posix.fd_t{ 0, 1, std.math.maxInt(posix.fd_t) }) |descriptor| {
        const stored: OptionalFd = .init(descriptor);
        try testing.expectEqual(descriptor, stored.get().?);
    }
}

test setsockopt {
    const io = testing.io;
    const listen_addr: net.IpAddress = try .parseIp4("127.0.0.1", 0);
    var listener = try listen_addr.listen(io, .{ .reuse_address = true });
    defer listener.deinit(io);
    const fd = listener.socket.handle;

    // The listener's options go through the same wrapper handoff's
    // listener hand-rolls errno for.
    try setsockopt(fd, posix.SOL.SOCKET, posix.SO.KEEPALIVE, 1);
    // A boolean option reads back non-zero: 1 on Linux, but a different flag
    // value on macOS (8 for KEEPALIVE, 4 for NODELAY).
    try testing.expect(try getsockopt(
        fd,
        posix.SOL.SOCKET,
        posix.SO.KEEPALIVE,
    ) != 0);

    // TCP_NODELAY through the same wrapper.
    try setsockopt(fd, posix.IPPROTO.TCP, posix.TCP.NODELAY, 1);
    try testing.expect(try getsockopt(
        fd,
        posix.IPPROTO.TCP,
        posix.TCP.NODELAY,
    ) != 0);

    // A bad level/name pair is the EINVAL runtime condition the wrapper
    // exists to surface (std maps it to `unreachable`).
    try testing.expectError(
        error.InvalidOptionValue,
        setsockopt(fd, posix.IPPROTO.TCP, 0xFFFF_FFFF, 1),
    );
}

test getpeername {
    const io = testing.io;
    const listen_addr = try net.IpAddress.parseIp4("127.0.0.1", 0);
    var listener = try listen_addr.listen(io, .{ .reuse_address = true });
    defer listener.deinit(io);
    const port = listener.socket.address.getPort();

    const connect_addr = try net.IpAddress.parseIp4("127.0.0.1", port);
    const client = try connect_addr.connect(io, .{ .mode = .stream });
    defer client.close(io);
    const server = try listener.accept(io);
    defer server.close(io);

    // The server side's peer is the client's local address.
    const peer = try getpeername(server.socket.handle);
    try testing.expectEqualSlices(u8, &.{ 127, 0, 0, 1 }, &peer.bytes);
    const client_local = try getsockname(client.socket.handle);
    try testing.expectEqual(peer.port, client_local.port);
}

test getsockname {
    const io = testing.io;
    const listen_addr = try net.IpAddress.parseIp4("127.0.0.1", 0);
    var listener = try listen_addr.listen(io, .{ .reuse_address = true });
    defer listener.deinit(io);
    const port = listener.socket.address.getPort();
    try testing.expect(port != 0);

    const connect_addr = try net.IpAddress.parseIp4("127.0.0.1", port);
    const client = try connect_addr.connect(io, .{ .mode = .stream });
    defer client.close(io);
    const server = try listener.accept(io);
    defer server.close(io);

    // The server side's local address is the listener's bound port.
    const server_local = try getsockname(server.socket.handle);
    try testing.expectEqual(port, server_local.port);
    try testing.expectEqualSlices(u8, &.{ 127, 0, 0, 1 }, &server_local.bytes);

    // The client side's local port is ephemeral, distinct from the bound port.
    const client_local = try getsockname(client.socket.handle);
    try testing.expectEqualSlices(u8, &.{ 127, 0, 0, 1 }, &client_local.bytes);
    try testing.expect(client_local.port != port);
}

test fillRandom {
    var a: [32]u8 = @splat(0);
    var b: [32]u8 = @splat(0);
    try fillRandom(&a);
    try fillRandom(&b);
    try testing.expect(!mem.eql(u8, &a, &b));
    try fillRandom(&.{});
}

test clockNs {
    const a = monotonicNs();
    const b = monotonicNs();
    try testing.expect(b >= a);
    const now = wallSec();
    try testing.expect(now > 1_000_000_000);
    const clock = @import("time.zig");
    const wall = @as(i64, @intCast(clock.now(.real).toSeconds()));
    try testing.expect(@abs(now - wall) <= 2);
}
