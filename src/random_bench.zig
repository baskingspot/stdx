//! The random module's benchmarks: the per-thread CSPRNG fill.

const stdx = @import("stdx");
const random = stdx.random;
const testingx = @import("testingx");

pub fn benchmarkRandomFill32(b: *testingx.B) !void {
    var buffer: [32]u8 = undefined;
    random.fill(&buffer);

    var sink: u64 = 0;
    defer b.keepAlive(sink);
    while (try b.loop()) {
        random.fill(&buffer);
        sink +%= buffer[0];
    }
}

pub fn benchmarkRandomFill1024(b: *testingx.B) !void {
    var buffer: [1024]u8 = undefined;
    random.fill(&buffer);

    var sink: u64 = 0;
    defer b.keepAlive(sink);
    while (try b.loop()) {
        random.fill(&buffer);
        sink +%= buffer[0] + buffer[buffer.len - 1];
    }
}
