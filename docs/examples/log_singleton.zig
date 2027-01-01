const std = @import("std");
const Io = std.Io;
const testing = std.testing;

const logx = @import("stdx").log;

// One global instance per distinct options value. An application installs
// `pub const std_options: std.Options = .{ .logFn = app_log.stdLogFn };`
// in its root file to route `std.log` through the same ring.
const app_log = logx.Singleton(.{
    .format = .json,
    .ring = .{ .slot_size = 512, .wake = .none },
});

test "singleton free functions and std.log hook share one sink" {
    var out_buf: [1024]u8 = undefined;
    var out: Io.Writer = .fixed(&out_buf);

    try app_log.init(testing.allocator, testing.io, 8, .{
        .sink = &out,
        .level = .info,
    });
    defer app_log.deinit(testing.allocator);

    app_log.setThreadId(1);
    defer app_log.clearThreadId();

    app_log.scoped(.net).info("ready", .{ .port = 8080 });
    app_log.stdLogFn(.warn, .tls, "peer closed after {d} bytes", .{64});

    app_log.drain();
    const written = out.buffered();
    try testing.expect(std.mem.find(u8, written, "\"tid\":1") != null);
    try testing.expect(
        std.mem.find(u8, written, "\"scope\":\"net\",\"tid\":1,\"message\":\"ready\"") != null,
    );
    try testing.expect(
        std.mem.find(u8, written, "\"scope\":\"tls\",\"tid\":1,") != null,
    );
    try testing.expect(
        std.mem.find(u8, written, "\"message\":\"peer closed after 64 bytes\"") != null,
    );
}
