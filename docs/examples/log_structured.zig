const std = @import("std");
const Io = std.Io;
const testing = std.testing;

const stdx = @import("stdx");
const logx = stdx.log;
const timex = stdx.time;

// JSON lines over a non-blocking MPSC ring. Use `.wake = .eventfd` for a poll
// loop or `.wake = .futex` for a dedicated consumer thread.
const AppLog = logx.Logger(.{
    .format = .json,
    .ring = .{ .slot_size = 512, .wake = .none },
});

test "log structured entries and share one tick timestamp" {
    var out_buf: [1024]u8 = undefined;
    var out: Io.Writer = .fixed(&out_buf);

    var logger: AppLog = undefined;
    try logger.init(testing.allocator, testing.io, 8, .{
        .sink = &out,
        .level = .info,
    });
    defer logger.deinit(testing.allocator);

    // Compute the monotonic-to-wall offset once at startup. Any loop that reads
    // CLOCK_MONOTONIC once per tick (such as `timex.CachedClock(.awake)` or
    // `baskingspot/uring`'s `loop.now()`) converts that sample with one add and
    // publishes it for every log call in the tick.
    const wall: timex.WallFromAwake = .compute();
    const tick_ns: i64 = @intCast(timex.now(.awake).nanoseconds);
    logx.setTimestamp(wall.toWall(.fromNanoseconds(tick_ns)));
    defer logx.clearTimestamp();

    const server = logger.scoped(.server);
    server.info("listening", .{ .port = 5432 });
    // Cap untrusted fields in encoded bytes so 6x JSON escaping cannot blow a slot.
    server.warn("auth rejected", .{ .user = logx.limit("bad\x00\x00name", 10) });
    // Less severe than the runtime floor: dropped before formatting.
    server.debug("ignored", .{ .fd = 9 });

    logger.drain();
    const written = out.buffered();
    try testing.expect(
        std.mem.find(u8, written, "\"message\":\"listening\",\"port\":5432") != null,
    );
    try testing.expect(std.mem.find(u8, written, "\"user\":\"bad\\u0000\"") != null);
    try testing.expect(std.mem.find(u8, written, "ignored") == null);
    try testing.expectEqual(0, logger.dropped());
}
