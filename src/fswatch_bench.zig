//! The cost of a quiet watcher, with root validation in both cases.

const std = @import("std");
const Io = std.Io;

const fswatch = @import("stdx").fswatch;
const testingx = @import("testingx");

pub fn benchmarkFswatchOpenClose(b: *testingx.B) !void {
    try measure(b, .open_close);
}

pub fn benchmarkFswatchIdle(b: *testingx.B) !void {
    try measure(b, .idle);
}

fn measure(b: *testingx.B, comptime operation: enum { open_close, idle }) !void {
    const cwd: Io.Dir = .cwd();
    var random: [12]u8 = undefined;
    b.io.random(&random);
    var buf: [64]u8 = undefined;
    const name = try std.mem.print(&buf, ".fswatch-{s}", .{std.fmt.bytesToHex(random, .lower)});
    try cwd.createDir(b.io, name, .default_dir);
    defer cwd.deleteDir(b.io, name) catch unreachable;
    const path = try cwd.realPathFileAlloc(b.io, name, b.allocator);
    defer b.allocator.free(path);
    switch (operation) {
        .open_close => while (try b.loop()) {
            var watcher = try fswatch.Watcher.init(b.allocator, b.io, path, .default);
            watcher.deinit();
        },
        .idle => {
            var watcher = try fswatch.Watcher.init(b.allocator, b.io, path, .default);
            defer watcher.deinit();
            while (try b.loop()) {
                if (try watcher.next() != null) return error.UnexpectedChange;
            }
        },
    }
}
