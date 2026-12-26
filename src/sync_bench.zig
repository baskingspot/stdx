//! The sync module's benchmarks: an uncontended lock and unlock, tryLock,
//! and the done path of Once.

const stdx = @import("stdx");
const sync = stdx.sync;
const testingx = @import("testingx");

pub fn benchmarkMutexLockUnlock(b: *testingx.B) !void {
    var mutex: sync.Mutex = .{};
    while (try b.loop()) {
        mutex.lock();
        mutex.unlock();
    }
}

pub fn benchmarkMutexTryLock(b: *testingx.B) !void {
    var mutex: sync.Mutex = .{};
    var taken: u32 = 0;
    defer b.keepAlive(taken);
    while (try b.loop()) {
        if (mutex.tryLock()) {
            taken +%= 1;
            mutex.unlock();
        }
    }
}

var once_sink: u32 = 0;

fn onceBump() void {
    once_sink +%= 1;
}

pub fn benchmarkOnceCall(b: *testingx.B) !void {
    var once: sync.Once = .{};
    once.call(onceBump);
    while (try b.loop()) {
        once.call(onceBump);
    }
    b.keepAlive(once_sink);
}
