//! The log module's benchmarks: the runtime level filter (value type and
//! singleton), warm versus cold timestamps, JSON and logfmt formatting
//! (plain, escaped/limited, and `{f}` format methods), and the full
//! producer-ring-consumer round trip.

const std = @import("std");
const Io = std.Io;
const time = std.time;

const stdx = @import("stdx");
const log = stdx.log;
const net = stdx.net;
const testingx = @import("testingx");

const JsonLog = log.Logger(.{ .format = .json, .ring = .{ .wake = .none } });
const LogfmtLog = log.Logger(.{ .format = .logfmt, .ring = .{ .wake = .none } });
const SyncJsonLog = log.Logger(.{ .format = .json, .mode = .sync, .ring = .{ .wake = .none } });
const SyncLogfmtLog = log.Logger(.{ .format = .logfmt, .mode = .sync, .ring = .{ .wake = .none } });
const BenchSingleton = log.Singleton(.{ .format = .json, .ring = .{ .wake = .none } });

const Route = enum { direct, pooled };

const warm_ts: Io.Timestamp = .fromNanoseconds(1737907200123 * time.ns_per_ms);
const sample_addr: net.Ip4Endpoint = .init(.{ 10, 42, 0, 17 }, 5432);

/// Filtered-out call on a `Logger` value: one monotonic level load and
/// an early return, with no formatting and no ring claim.
pub fn benchmarkLogFiltered(b: *testingx.B) !void {
    var scratch: [256]u8 = undefined;
    var sink: Io.Writer.Discarding = .init(&scratch);
    var logger: JsonLog = undefined;
    try logger.init(b.allocator, undefined, 16, .{ .sink = &sink.writer, .level = .info });
    defer logger.deinit(b.allocator);

    log.setTimestamp(warm_ts);
    defer log.setTimestamp(.zero);

    var i: u64 = 0;
    while (try b.loop()) : (i +%= 1) {
        b.blackBox(&logger).debug(.server, "filtered", .{ .seq = i, .addr = sample_addr });
    }
    b.keepAlive(sink.fullCount());
}

/// Filtered-out call on a `Singleton`: in fast mode the init check
/// compiles out completely, so this should match `benchmarkLogFiltered`.
pub fn benchmarkLogSingletonFiltered(b: *testingx.B) !void {
    var scratch: [256]u8 = undefined;
    var sink: Io.Writer.Discarding = .init(&scratch);
    try BenchSingleton.init(b.allocator, undefined, 16, .{ .sink = &sink.writer, .level = .info });
    defer BenchSingleton.deinit(b.allocator);

    log.setTimestamp(warm_ts);
    defer log.setTimestamp(.zero);

    var i: u64 = 0;
    while (try b.loop()) : (i +%= 1) {
        BenchSingleton.scoped(.server).debug("filtered", .{
            .seq = b.blackBox(i),
            .addr = sample_addr,
        });
    }
    b.keepAlive(sink.fullCount());
}

/// JSON line serialization with cached thread timestamp and mixed field
/// types (int, string, enum, `{f}` endpoint).
pub fn benchmarkLogFormatJsonWarm(b: *testingx.B) !void {
    var scratch: [256]u8 = undefined;
    var sink: Io.Writer.Discarding = .init(&scratch);
    var logger: JsonLog = undefined;
    try logger.init(b.allocator, undefined, 16, .{ .sink = &sink.writer, .level = .info });
    defer logger.deinit(b.allocator);

    log.setTimestamp(warm_ts);
    defer log.setTimestamp(.zero);

    var line_buf: [512]u8 = undefined;
    var total: usize = 0;
    defer b.keepAlive(total);
    var i: u64 = 0;
    while (try b.loop()) : (i +%= 1) {
        const line = logger.formatLine(.info, "connection accepted", .{
            .fd = i,
            .addr = sample_addr,
            .route = Route.direct,
            .cipher = "TLS_AES_128_GCM_SHA256",
        }, &line_buf);
        total +%= line.len;
    }
}

/// Same JSON serialization with an unset thread timestamp, forcing a
/// direct `.real` clock read per line.
pub fn benchmarkLogFormatJsonColdTimestamp(b: *testingx.B) !void {
    var scratch: [256]u8 = undefined;
    var sink: Io.Writer.Discarding = .init(&scratch);
    var logger: JsonLog = undefined;
    try logger.init(b.allocator, undefined, 16, .{ .sink = &sink.writer, .level = .info });
    defer logger.deinit(b.allocator);

    log.setTimestamp(.zero);

    var line_buf: [512]u8 = undefined;
    var total: usize = 0;
    defer b.keepAlive(total);
    var i: u64 = 0;
    while (try b.loop()) : (i +%= 1) {
        const line = logger.formatLine(.info, "connection accepted", .{
            .fd = i,
            .addr = sample_addr,
            .route = Route.direct,
            .cipher = "TLS_AES_128_GCM_SHA256",
        }, &line_buf);
        total +%= line.len;
    }
}

/// JSON serialization of a capped untrusted field with quotes, control
/// bytes, and invalid UTF-8 exercising the byte-by-byte escape loop.
pub fn benchmarkLogFormatJsonLimitedEscaped(b: *testingx.B) !void {
    var scratch: [256]u8 = undefined;
    var sink: Io.Writer.Discarding = .init(&scratch);
    var logger: JsonLog = undefined;
    try logger.init(b.allocator, undefined, 16, .{ .sink = &sink.writer, .level = .info });
    defer logger.deinit(b.allocator);

    log.setTimestamp(warm_ts);
    defer log.setTimestamp(.zero);

    const untrusted = "user\"name\\with\ncontrols\x01\x02and\xffbadutf8_padding_0123456789";
    var line_buf: [512]u8 = undefined;
    var total: usize = 0;
    defer b.keepAlive(total);
    while (try b.loop()) {
        const line = logger.formatLine(.warn, "auth failed", .{
            .username = log.limit(b.blackBox(untrusted), 128),
        }, &line_buf);
        total +%= line.len;
    }
}

/// Logfmt line serialization with cached timestamp.
pub fn benchmarkLogFormatLogfmtWarm(b: *testingx.B) !void {
    var scratch: [256]u8 = undefined;
    var sink: Io.Writer.Discarding = .init(&scratch);
    var logger: LogfmtLog = undefined;
    try logger.init(b.allocator, undefined, 16, .{ .sink = &sink.writer, .level = .info });
    defer logger.deinit(b.allocator);

    log.setTimestamp(warm_ts);
    defer log.setTimestamp(.zero);

    var line_buf: [512]u8 = undefined;
    var total: usize = 0;
    defer b.keepAlive(total);
    var i: u64 = 0;
    while (try b.loop()) : (i +%= 1) {
        const line = logger.formatLine(.info, "connection accepted", .{
            .fd = i,
            .addr = sample_addr,
            .route = Route.direct,
            .cipher = "TLS_AES_128_GCM_SHA256",
        }, &line_buf);
        total +%= line.len;
    }
}

/// Full emit + drain round trip through the MPSC ring into a discarding
/// writer: claim, JSON serialize, commit, read, write, release, flush.
pub fn benchmarkLogRoundTripJson(b: *testingx.B) !void {
    var scratch: [4096]u8 = undefined;
    var sink: Io.Writer.Discarding = .init(&scratch);
    var logger: JsonLog = undefined;
    try logger.init(b.allocator, undefined, 64, .{ .sink = &sink.writer, .level = .info });
    defer logger.deinit(b.allocator);

    log.setTimestamp(warm_ts);
    defer log.setTimestamp(.zero);

    var i: u64 = 0;
    while (try b.loop()) : (i +%= 1) {
        logger.info(.server, "connection accepted", .{
            .fd = i,
            .addr = sample_addr,
            .route = Route.direct,
        });
        logger.drain();
    }
    b.keepAlive(sink.fullCount());
}

/// Synchronous JSON line: serialize on the producing thread, lock, write,
/// and flush inline. The counterpart to `benchmarkLogRoundTripJson`.
pub fn benchmarkLogSyncJson(b: *testingx.B) !void {
    var scratch: [4096]u8 = undefined;
    var sink: Io.Writer.Discarding = .init(&scratch);
    var logger: SyncJsonLog = undefined;
    try logger.init(b.allocator, undefined, 16, .{ .sink = &sink.writer, .level = .info });
    defer logger.deinit(b.allocator);

    log.setTimestamp(warm_ts);
    defer log.setTimestamp(.zero);

    var i: u64 = 0;
    while (try b.loop()) : (i +%= 1) {
        logger.info(.server, "connection accepted", .{
            .fd = i,
            .addr = sample_addr,
            .route = Route.direct,
        });
    }
    b.keepAlive(sink.fullCount());
}

/// Synchronous logfmt line through the same inline locked path.
pub fn benchmarkLogSyncLogfmt(b: *testingx.B) !void {
    var scratch: [4096]u8 = undefined;
    var sink: Io.Writer.Discarding = .init(&scratch);
    var logger: SyncLogfmtLog = undefined;
    try logger.init(b.allocator, undefined, 16, .{ .sink = &sink.writer, .level = .info });
    defer logger.deinit(b.allocator);

    log.setTimestamp(warm_ts);
    defer log.setTimestamp(.zero);

    var i: u64 = 0;
    while (try b.loop()) : (i +%= 1) {
        logger.info(.server, "connection accepted", .{
            .fd = i,
            .addr = sample_addr,
            .route = Route.direct,
        });
    }
    b.keepAlive(sink.fullCount());
}

/// `std.log` hook round trip through the singleton.
pub fn benchmarkLogStdLogHook(b: *testingx.B) !void {
    var scratch: [4096]u8 = undefined;
    var sink: Io.Writer.Discarding = .init(&scratch);
    try BenchSingleton.init(b.allocator, undefined, 64, .{ .sink = &sink.writer, .level = .info });
    defer BenchSingleton.deinit(b.allocator);

    log.setTimestamp(warm_ts);
    defer log.setTimestamp(.zero);

    var i: u64 = 0;
    while (try b.loop()) : (i +%= 1) {
        BenchSingleton.stdLogFn(.info, .server, "accepted fd={d} addr={f}", .{ i, sample_addr });
        BenchSingleton.drain();
    }
    b.keepAlive(sink.fullCount());
}
