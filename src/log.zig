//! Structured logging: a level, a comptime scope tag, a message, and a
//! tuple of key/value fields, serialized as JSON or as logfmt.
//!
//! Two layers. `Logger(options)` is the value type: the caller owns an
//! instance, owns its ring, and drains it from the loop it already runs.
//! `Singleton(options)` puts the same type behind a namespace with one
//! global instance and free functions, so a call site reads
//! `log.scoped(.server).info("listening", .{ .addr = addr })` like
//! `std.log`, and `Singleton.stdLogFn` installs as `std_options.logFn`
//! to route std's own logging through the same sink.
//!
//! In `.ring` mode a producer never blocks. It claims a slot of a
//! `slot_ring.Mpsc`, serializes the entry into it, and commits. A full
//! ring refuses the entry and counts it (`dropped`); the consumer drains
//! in order and stops at the first uncommitted claim. The policy is
//! `.drop_new`, so the loss is the newest entries and every refusal is
//! accounted.
//!
//! `Options.mode` selects the path at compile time. `.ring` is the
//! production shape above. `.sync` writes each entry on the producing
//! thread straight to the sink under a per-logger lock and flushes it
//! before the call returns, for diagnostic builds that must not lose
//! entries behind a stalled consumer or a crash. A producer waits while
//! another holds the lock and while the sink write or flush runs. A sink
//! write or flush failure counts as one `dropped` entry; there is no ring
//! to refuse a claim. Producer call sites are identical in both modes.
//!
//! Timestamps come from the caller. A thread calls `setTimestamp` once
//! per tick with its own cached sample, and the entries it emits carry
//! that sample. A thread that never set one calls `Options.timestamp`
//! (or reads `.real` directly when it is null), so an unset timestamp
//! is correct, only slower. No clock call happens on the warm path, and
//! a worker's entry carries the same sample its loop acted on.
//!
//! The `std.log` hook maps std's four levels onto `error`, `warn`,
//! `info`, and `debug`, keeps the scope tag, and renders the format
//! string into the entry's message. Key/value fields come only from the
//! direct API: a format string has no field names.
//!
//! Linux only, because the transport is.

const std = @import("std");
const atomic = std.atomic;
const assert = std.debug.assert;
const Io = std.Io;
const json = std.json;
const math = std.math;
const mem = std.mem;
const Allocator = mem.Allocator;
const linux = std.os.linux;
const testing = std.testing;
const Thread = std.Thread;
const time = std.time;
const builtin = @import("builtin");

const jsonx = @import("json.zig");
const slot_ring = @import("slot_ring.zig");
const sync = @import("sync.zig");
const term = @import("term.zig");
const timex = @import("time.zig");

const tracks_init = builtin.mode.runtimeSafety() or builtin.is_test;

/// Log levels, severity-ordered for the numeric runtime filter.
pub const Level = enum(u8) {
    panic,
    @"error",
    warn,
    info,
    debug,
    trace,

    /// Three-character abbreviation for the logfmt format.
    pub fn abbrev(comptime level: Level) []const u8 {
        return switch (level) {
            .panic => "PAN",
            .@"error" => "ERR",
            .warn => "WRN",
            .info => "INF",
            .debug => "DBG",
            .trace => "TRC",
        };
    }
};

/// The entry encoding. JSON is the production format: one object per
/// line, with a millisecond Unix timestamp. logfmt is the dev format:
/// colored, with a microsecond timestamp relative to `init`.
pub const Format = enum { json, logfmt };

/// Where an entry goes. Comptime, because the two paths compile to
/// different code and the ring is the production path.
pub const Mode = enum {
    /// Producers claim a slot of a `slot_ring.Mpsc`; a consumer drains to
    /// the sink. A full ring refuses the new entry and counts it.
    ring,
    /// Each producer serializes and writes its own entry to the sink
    /// inline, under a lock, and flushes it before returning. A producer
    /// waits while another holds the lock or while the sink write or flush
    /// runs. No ring or consumer is allocated. For diagnostic builds.
    sync,
};

/// Comptime configuration. The format picks a serializer at compile
/// time, `trace` gates `.trace` call sites at compile time, `mode` picks
/// the ring or inline path, and the ring fields are `slot_ring.Mpsc`'s
/// own.
// ast-grep-ignore: public-struct-field-default -- comptime config: call sites override one knob
pub const Options = struct {
    format: Format = .json,
    /// Enable `.trace` call sites. When false, `trace(...)` compiles
    /// out before evaluating field formatting or touching the ring.
    trace: bool = false,
    /// Ring transport or synchronous inline writes. See `Mode`.
    mode: Mode = .ring,
    /// The ring transport in `.ring` mode. In `.sync` mode the transport
    /// fields are unused, and `slot_size - 8` (`payload_size`) bounds the
    /// line buffer, so an entry that fits in a ring slot fits in either
    /// mode.
    ring: slot_ring.Options = .{ .wake = .eventfd },
    /// Cold-thread timestamp source and `init` start time. Used when a
    /// thread has not called `setTimestamp`, and once in `init` to
    /// anchor logfmt relative timestamps. Null reads `time.now(.real)`.
    timestamp: ?*const fn () Io.Timestamp = null,
};

/// A byte slice whose serialized output is capped at `max_bytes` bytes
/// inside the serializer, on a UTF-8 codepoint boundary. Use for
/// untrusted or unbounded fields so escaping expansion (up to 6x in
/// JSON) cannot overflow the fixed ring slot.
pub const Limited = struct {
    bytes: []const u8,
    max_bytes: usize,
};

/// Wrap `bytes` so the serializer emits at most `max_bytes` encoded
/// bytes (excluding the enclosing quotes), stopping on a UTF-8
/// codepoint boundary.
pub fn limit(bytes: []const u8, max_bytes: usize) Limited {
    return .{ .bytes = bytes, .max_bytes = max_bytes };
}

/// Runtime configuration for `init`, and for `Singleton.init`.
pub const Config = struct {
    /// Where entries land: drained entries in `.ring` mode, or each entry
    /// written inline in `.sync` mode. The writer is borrowed and must
    /// outlive every emit and drain. In `.sync` mode the logger serializes
    /// its own writes with a lock; do not write to the same sink
    /// concurrently from outside the logger.
    sink: *Io.Writer,
    /// The runtime level floor. `setLevel` replaces it.
    level: Level,
};

/// The emitting thread's identity, included as `tid` in JSON entries and
/// `tid=` in logfmt. Threads that never register emit no field. One
/// value per thread, shared by every `Logger` in the process: the
/// identity belongs to the thread, not to the logger.
threadlocal var thread_id: ?u16 = null;

/// Register the calling thread's identity in log output. Call once at
/// thread entry.
pub fn setThreadId(id: u16) void {
    thread_id = id;
}

/// Clear the calling thread's identity (tests; a worker never does).
pub fn clearThreadId() void {
    thread_id = null;
}

/// The emitting thread's cached timestamp, set by `setTimestamp` once
/// per tick. Zero means never set: the read falls back to
/// `Options.timestamp`, or `.real` when it is null.
threadlocal var thread_timestamp: Io.Timestamp = .zero;

/// Store the calling thread's timestamp. A loop calls this once per
/// iteration with the sample it already took (for example from
/// `time.WallFromAwake.toWall`), and every entry the thread emits
/// carries that sample.
pub fn setTimestamp(ts: Io.Timestamp) void {
    thread_timestamp = ts;
}

/// Clear the calling thread's cached timestamp so later entries fall
/// back to `Options.timestamp` (or `.real` when it is null).
pub fn clearTimestamp() void {
    thread_timestamp = .zero;
}

inline fn coldTimestamp(comptime options: Options) Io.Timestamp {
    if (options.timestamp) |f| return f();
    return timex.now(.real);
}

inline fn readTimestamp(comptime options: Options) Io.Timestamp {
    if (thread_timestamp.nanoseconds != 0) return thread_timestamp;
    return coldTimestamp(options);
}

/// A logging instance: one MPSC ring in `.ring` mode, or inline locked
/// writes in `.sync` mode, plus a runtime level and a sink.
///
/// The caller initializes it before any thread that logs and drains it
/// from the loop that owns the sink in `.ring` mode. `deinit` requires no
/// producers or consumer left, the same contract as the ring's.
pub fn Logger(comptime options: Options) type {
    comptime {
        if (options.mode == .ring and options.ring.on_full != .drop_new) {
            @compileError("log.Logger: the drain owns its read position, " ++
                "so on_full must be .drop_new");
        }
        if (options.ring.slot_size < 256) {
            @compileError("log.Logger: slot_size must be at least 256 bytes " ++
                "so the truncation marker always fits");
        }
    }

    return struct {
        const Self = @This();

        /// The ring type, exposed so a caller can size buffers from
        /// `payload_size`.
        pub const Ring = slot_ring.Mpsc(options.ring);
        pub const payload_size = Ring.payload_size;
        pub const trace_enabled = options.trace;

        ring: if (options.mode == .ring) Ring else void,
        level: atomic.Value(Level),
        sink: *Io.Writer,
        /// Process start, for logfmt's relative timestamps.
        start: Io.Timestamp,
        /// The consumer's read position, owned here and advanced only
        /// past a committed entry that was released.
        read_head: if (options.mode == .ring) u64 else void,
        dropped_count: atomic.Value(u64),
        /// Serializes inline writes from multiple producers in `.sync`
        /// mode, because `Io.Writer` and the single-threaded stdio
        /// streams are not safe for concurrent writers.
        write_lock: if (options.mode == .sync) sync.Mutex else void,
        /// Set when a sync write failed partway through a line, so the next
        /// entry writes a newline first instead of gluing onto the fragment.
        write_broken: if (options.mode == .sync) bool else void,
        /// Tracks `requestShutdown` in `.sync` mode, where no consumer
        /// thread exists to observe it.
        shutdown_flag: if (options.mode == .sync) atomic.Value(bool) else void,

        /// Initialize the ring and bind the sink. `num_slots` rounds up
        /// to a power of two and `io` is the futex backend for that flavor
        /// and ignored by the others. In `.sync` mode `gpa`, `io`, and
        /// `num_slots` are unused: no ring is allocated.
        pub fn init(
            self: *Self,
            gpa: Allocator,
            io: Io,
            num_slots: usize,
            config: Config,
        ) !void {
            if (comptime options.mode == .ring) {
                try self.ring.init(gpa, io, num_slots);
                self.read_head = 0;
            } else {
                self.write_lock = sync.Mutex.init;
                self.write_broken = false;
                self.shutdown_flag = .init(false);
            }
            self.level = .init(config.level);
            self.sink = config.sink;
            // Anchor logfmt relative timestamps on the same time base
            // cold threads read from.
            self.start = coldTimestamp(options);
            self.dropped_count = .init(0);
        }

        /// Free the ring. Requires no producers, consumer, or leases.
        /// `.sync` mode holds no resource; this only clears the instance.
        pub fn deinit(self: *Self, gpa: Allocator) void {
            if (comptime options.mode == .ring) {
                self.ring.deinit(gpa);
            }
            self.* = undefined;
        }

        /// Adopt a new runtime level floor. Entries less severe than it
        /// drop before any formatting work. Safe from any thread: the
        /// level is one atomic word.
        pub fn setLevel(self: *Self, level: Level) void {
            self.level.store(level, .monotonic);
        }

        /// The current level floor.
        pub fn getLevel(self: *const Self) Level {
            return self.level.load(.monotonic);
        }

        // The producer path, one method per level. `scope` is a comptime
        // tag: it costs nothing and the field name stays static.

        pub fn panic(
            self: *Self,
            comptime scope: ?@EnumLiteral(),
            comptime msg: []const u8,
            args: anytype,
        ) void {
            @branchHint(.cold);
            self.emit(scope, .panic, msg, args);
        }

        pub fn err(
            self: *Self,
            comptime scope: ?@EnumLiteral(),
            comptime msg: []const u8,
            args: anytype,
        ) void {
            @branchHint(.cold);
            self.emit(scope, .@"error", msg, args);
        }

        pub fn warn(
            self: *Self,
            comptime scope: ?@EnumLiteral(),
            comptime msg: []const u8,
            args: anytype,
        ) void {
            @branchHint(.unlikely);
            self.emit(scope, .warn, msg, args);
        }

        pub fn info(
            self: *Self,
            comptime scope: ?@EnumLiteral(),
            comptime msg: []const u8,
            args: anytype,
        ) void {
            self.emit(scope, .info, msg, args);
        }

        pub fn debug(
            self: *Self,
            comptime scope: ?@EnumLiteral(),
            comptime msg: []const u8,
            args: anytype,
        ) void {
            self.emit(scope, .debug, msg, args);
        }

        pub fn trace(
            self: *Self,
            comptime scope: ?@EnumLiteral(),
            comptime msg: []const u8,
            args: anytype,
        ) void {
            if (comptime !options.trace) return;
            self.emit(scope, .trace, msg, args);
        }

        /// A logger that tags every entry with one scope, handoff's
        /// `log.scoped(.server).info(...)` shape.
        /// The scoped wrapper type, `Logger.scoped`'s return.
        pub fn scoped(self: *Self, comptime scope: @EnumLiteral()) ScopedLogger(Self, scope) {
            return .{ .logger = self };
        }

        /// An entry whose message is already rendered: the `std.log`
        /// hook's path. No fields, because a format string has none.
        pub fn logFormatted(
            self: *Self,
            comptime level: Level,
            comptime scope: ?@EnumLiteral(),
            message: []const u8,
        ) void {
            self.emit(scope, level, message, .{});
        }

        fn emit(
            self: *Self,
            comptime scope: ?@EnumLiteral(),
            comptime level: Level,
            msg: []const u8,
            args: anytype,
        ) void {
            if (comptime level == .trace and !options.trace) return;
            if (@backingInt(level) > @backingInt(self.level.load(.monotonic))) return;

            const ts = readTimestamp(options);

            if (comptime options.mode == .sync) {
                self.emitSync(scope, level, msg, ts, args);
            } else {
                var lease = self.ring.acquire() orelse {
                    // A full ring of undrained entries: this one drops, and
                    // the count closes the total with `head`.
                    _ = self.dropped_count.fetchAdd(1, .monotonic);
                    if (comptime level == .panic) @panic(msg);
                    return;
                };
                var w = lease.writer();
                serializeEntry(options.format, self.start, scope, level, msg, ts, args, &w) catch {
                    // The entry outgrew its slot: emit a marker instead of
                    // dropping it silently. The marker is tiny, so it fits.
                    w = lease.writer();
                    serializeEntry(
                        options.format,
                        self.start,
                        scope,
                        .@"error",
                        "log entry truncated",
                        ts,
                        .{ .slot = lease.index() },
                        &w,
                    ) catch unreachable;
                };
                assert(w.end > 0); // the timestamp field alone exceeds zero

                // The newline is drain-side: the slot holds the entry only,
                // so a payload-filling entry plus its newline cannot overflow.
                lease.commit(&self.ring, @intCast(w.end));
            }

            if (comptime level == .panic) @panic(msg);
        }

        /// The `.sync` producer: serialize one entry and its trailing
        /// newline into a fixed stack buffer using the same serializer as
        /// the ring path, then write the line to the sink under the lock
        /// and flush. The source slices are copied before this returns, so
        /// a caller can reuse the buffer right after the emit. A failed
        /// write or flush counts one `dropped` entry. After a failed write,
        /// the next entry writes a newline first so it cannot glue onto a
        /// partial line.
        fn emitSync(
            self: *Self,
            comptime scope: ?@EnumLiteral(),
            comptime level: Level,
            msg: []const u8,
            ts: Io.Timestamp,
            args: anytype,
        ) void {
            var line_buf: [payload_size + 1]u8 = undefined;
            var w: Io.Writer = .fixed(line_buf[0..payload_size]);
            serializeEntry(options.format, self.start, scope, level, msg, ts, args, &w) catch {
                // The entry outgrew the line buffer: emit a truncation
                // marker instead of dropping it silently. A sync entry has
                // no ring slot to name.
                w = .fixed(line_buf[0..payload_size]);
                serializeEntry(
                    options.format,
                    self.start,
                    scope,
                    .@"error",
                    "log entry truncated",
                    ts,
                    .{},
                    &w,
                ) catch unreachable;
            };
            assert(w.end > 0); // the timestamp field alone exceeds zero
            line_buf[w.end] = '\n';
            const line = line_buf[0 .. w.end + 1];

            self.write_lock.lock();
            var ok = true;
            if (self.write_broken) {
                self.sink.writeByte('\n') catch {
                    ok = false;
                };
                if (ok) self.write_broken = false;
            }
            if (ok) {
                self.sink.writeAll(line) catch {
                    self.write_broken = true;
                    ok = false;
                };
            }
            if (ok) {
                self.sink.flush() catch {
                    ok = false;
                };
            }
            self.write_lock.unlock();
            if (!ok) _ = self.dropped_count.fetchAdd(1, .monotonic);
        }

        /// One entry, newline included, formatted into `buf` and never
        /// queued: for a writer that must not touch the ring or stdio (a
        /// watchdog's last line). Ignores the level filter. An entry
        /// that does not fit is cut at `buf`'s end, newline kept.
        pub fn formatLine(
            self: *const Self,
            comptime level: Level,
            msg: []const u8,
            args: anytype,
            buf: []u8,
        ) []const u8 {
            assert(buf.len > 1);
            var w: Io.Writer = .fixed(buf);
            serializeEntry(
                options.format,
                self.start,
                null,
                level,
                msg,
                readTimestamp(options),
                args,
                &w,
            ) catch {}; // ziglint-ignore: Z026
            // The newline is the last byte whatever the entry did: an
            // entry that filled the buffer gives one byte back, so a cut
            // line still ends in its newline and is never empty.
            if (w.end == buf.len) w.undo(1);
            w.writeByte('\n') catch unreachable;
            return w.buffered();
        }

        // The consumer path.

        /// Drain committed entries to the sink and flush it. The pairing
        /// is the contract: an unflushed drain leaves lines stranded in
        /// the buffer. Call it when `pollFd` reads ready, and once more
        /// after the producers join.
        pub fn drain(self: *Self) void {
            if (comptime options.mode == .ring) {
                // Acknowledge the doorbell counter first: the ring is the
                // source of truth, the fd only arms the next poll.
                if (comptime options.ring.wake == .eventfd) self.ring.ackDoorbell();

                const head = self.ring.head();
                var wrote_anything = false;
                while (self.read_head < head) : (self.read_head += 1) {
                    // A claim not committed yet: the walk stops here, so
                    // nothing behind it is skipped and the next drain
                    // retries this position.
                    const msg = self.ring.read(self.read_head) orelse break;
                    // I/O errors are swallowed: a logger must not crash the
                    // program, and a failed sink write is not recoverable.
                    self.sink.writeAll(msg.payload) catch {}; // ziglint-ignore: Z026
                    self.sink.writeByte('\n') catch {}; // ziglint-ignore: Z026
                    msg.release();
                    wrote_anything = true;
                }

                // Flush only when lines were written: an empty drain, from a
                // spurious or coalesced wake, must not pay the syscall.
                if (wrote_anything) self.sink.flush() catch {}; // ziglint-ignore: Z026
            }
        }

        /// Entries not delivered, one per refusal or failed write. In
        /// `.ring` mode a full ring refuses the new entry, and every
        /// entry is delivered or refused, so this closes the total with
        /// `ring.head()`. In `.sync` mode this counts entries whose write
        /// or flush failed; bytes the sink had buffered may still come out
        /// later.
        pub fn dropped(self: *const Self) u64 {
            return self.dropped_count.load(.monotonic);
        }

        /// A committed entry sits at the read position: the condition
        /// that skips the wait after arming the doorbell. Always false in
        /// `.sync` mode, which has no ring.
        pub fn hasUndrained(self: *const Self) bool {
            if (comptime options.mode == .sync) {
                return false;
            } else {
                return self.ring.read(self.read_head) != null;
            }
        }

        /// The fd to poll alongside the loop's other descriptors, or -1
        /// in `.sync` mode (no ring or doorbell). `.eventfd` only.
        pub fn pollFd(self: *const Self) i32 {
            if (comptime options.mode == .sync) {
                return -1;
            } else {
                comptime assert(options.ring.wake == .eventfd);
                return self.ring.pollFd();
            }
        }

        /// Arm the doorbell for the wait about to happen, and disarm on
        /// every wake. `.eventfd` only. No-op in `.sync` mode.
        pub fn armDoorbell(self: *Self) void {
            if (comptime options.mode == .sync) {
                return;
            } else {
                comptime assert(options.ring.wake == .eventfd);
                self.ring.armDoorbell();
            }
        }

        /// Disarm the doorbell: a consumer that stays armed pays a poke
        /// per commit. `.eventfd` only. No-op in `.sync` mode.
        pub fn disarmDoorbell(self: *Self) void {
            if (comptime options.mode == .sync) {
                return;
            } else {
                comptime assert(options.ring.wake == .eventfd);
                self.ring.disarmDoorbell();
            }
        }

        /// Park the consumer thread until a committed entry is ready at
        /// the read position or `requestShutdown` is called. Returns
        /// true when data may be available, false on shutdown. `.futex`
        /// only. In `.sync` mode this always returns false, so a consumer
        /// loop exits at once.
        pub fn waitForData(self: *Self) bool {
            if (comptime options.mode == .sync) {
                return false;
            } else {
                comptime assert(options.ring.wake == .futex);
                return self.ring.waitForData(self.read_head);
            }
        }

        /// Signal a `.futex` consumer thread to wake and exit after
        /// draining remaining entries. Call after every producer has
        /// finished. `.futex` only. In `.sync` mode this only records the
        /// flag, because there is no consumer to wake.
        pub fn requestShutdown(self: *Self) void {
            if (comptime options.mode == .sync) {
                self.shutdown_flag.store(true, .release);
            } else {
                comptime assert(options.ring.wake == .futex);
                self.ring.requestShutdown();
            }
        }

        /// Reports whether `requestShutdown` has been called. `.futex`
        /// only. In `.sync` mode it reports the recorded flag.
        pub fn isShutdown(self: *const Self) bool {
            if (comptime options.mode == .sync) {
                return self.shutdown_flag.load(.acquire);
            } else {
                comptime assert(options.ring.wake == .futex);
                return self.ring.isShutdown();
            }
        }
    };
}

/// A global instance with free functions, the `std.log` shape. One
/// instantiation per distinct `options`, so two call sites that ask for
/// the same configuration share one instance.
///
/// Call `init` before logging or spawning threads, and `deinit` only
/// after every producer thread has joined. In safety-checked builds
/// (debug and safe builds), logging before `init` panics with an
/// explicit message; in fast mode, the check compiles out completely.
/// Under `zig build test`, uninitialized producer calls serialize into
/// a stack buffer and discard so unit tests exercise field formatters
/// without leaking memory or file descriptors; tests that assert on
/// output call `init` and `deinit` themselves.
pub fn Singleton(comptime options: Options) type {
    return struct {
        const Log = Logger(options);

        pub const payload_size = Log.payload_size;
        pub const trace_enabled = Log.trace_enabled;

        var instance: Log = undefined;
        var initialized: if (tracks_init) bool else void = if (tracks_init) false else {};
        var test_level: if (builtin.is_test) atomic.Value(Level) else void =
            if (builtin.is_test) .init(.info) else {};

        /// Initialize the global instance. Call once before logging or
        /// spawning threads.
        pub fn init(gpa: Allocator, io: Io, num_slots: usize, config: Config) !void {
            if (comptime tracks_init) {
                if (initialized) {
                    @panic("stdx.log.Singleton.init called twice without deinit");
                }
            }
            try instance.init(gpa, io, num_slots, config);
            if (comptime tracks_init) initialized = true;
        }

        /// Tear the global instance down. Call only after every
        /// producer thread has joined.
        pub fn deinit(gpa: Allocator) void {
            requireInit("deinit");
            if (comptime tracks_init) initialized = false;
            if (comptime builtin.is_test) test_level.store(.info, .monotonic);
            instance.deinit(gpa);
        }

        inline fn requireInit(comptime caller: []const u8) void {
            if (comptime tracks_init) {
                if (!initialized) {
                    @panic("stdx.log.Singleton." ++ caller ++
                        " called before init(); call init() before logging or spawning threads");
                }
            }
        }

        pub fn panic(comptime msg: []const u8, args: anytype) void {
            @branchHint(.cold);
            emit(null, .panic, msg, args);
        }

        pub fn err(comptime msg: []const u8, args: anytype) void {
            @branchHint(.cold);
            emit(null, .@"error", msg, args);
        }

        pub fn warn(comptime msg: []const u8, args: anytype) void {
            @branchHint(.unlikely);
            emit(null, .warn, msg, args);
        }

        pub fn info(comptime msg: []const u8, args: anytype) void {
            emit(null, .info, msg, args);
        }

        pub fn debug(comptime msg: []const u8, args: anytype) void {
            emit(null, .debug, msg, args);
        }

        pub fn trace(comptime msg: []const u8, args: anytype) void {
            if (comptime !options.trace) return;
            emit(null, .trace, msg, args);
        }

        /// The scoped namespace, `log.scoped(.server).info(...)`.
        // ziglint-ignore: Z005 — matches std.log's scoped logger API.
        pub fn scoped(comptime scope: @EnumLiteral()) type {
            return struct {
                pub fn panic(comptime msg: []const u8, args: anytype) void {
                    @branchHint(.cold);
                    emit(scope, .panic, msg, args);
                }

                pub fn err(comptime msg: []const u8, args: anytype) void {
                    @branchHint(.cold);
                    emit(scope, .@"error", msg, args);
                }

                pub fn warn(comptime msg: []const u8, args: anytype) void {
                    @branchHint(.unlikely);
                    emit(scope, .warn, msg, args);
                }

                pub fn info(comptime msg: []const u8, args: anytype) void {
                    emit(scope, .info, msg, args);
                }

                pub fn debug(comptime msg: []const u8, args: anytype) void {
                    emit(scope, .debug, msg, args);
                }

                pub fn trace(comptime msg: []const u8, args: anytype) void {
                    if (comptime !options.trace) return;
                    emit(scope, .trace, msg, args);
                }
            };
        }

        fn emit(
            comptime scope: ?@EnumLiteral(),
            comptime level: Level,
            msg: []const u8,
            args: anytype,
        ) void {
            if (comptime level == .trace and !options.trace) return;
            if (comptime builtin.is_test) {
                if (!initialized) {
                    if (@backingInt(level) > @backingInt(test_level.load(.monotonic))) return;
                    var scratch: [Log.payload_size]u8 = undefined;
                    var w: Io.Writer = .fixed(&scratch);
                    serializeEntry(
                        options.format,
                        .zero,
                        scope,
                        level,
                        msg,
                        readTimestamp(options),
                        args,
                        &w,
                    ) catch {}; // ziglint-ignore: Z026
                    if (comptime level == .panic) @panic(msg);
                    return;
                }
            } else {
                requireInit("emit");
            }
            instance.emit(scope, level, msg, args);
        }

        /// The `std.log` hook. Install it as
        /// `pub const std_options: std.Options = .{ .logFn = log.stdLogFn };`
        ///
        /// std's levels map to `error`, `warn`, `info`, and `debug`; the
        /// scope tag passes through, so `std.log.scoped(.foo)` keeps its
        /// tag; the format string renders into the entry's message,
        /// truncated with an ellipsis if it does not fit.
        pub fn stdLogFn(
            comptime level: std.log.Level,
            comptime scope: @EnumLiteral(),
            comptime fmt: []const u8,
            args: anytype,
        ) void {
            const mapped: Level = switch (level) {
                .err => .@"error",
                .warn => .warn,
                .info => .info,
                .debug => .debug,
            };

            if (comptime builtin.is_test) {
                if (!initialized) {
                    if (@backingInt(mapped) > @backingInt(test_level.load(.monotonic))) return;
                    var msg_buf: [512]u8 = undefined;
                    var mw: Io.Writer = .fixed(&msg_buf);
                    mw.print(fmt, args) catch {}; // ziglint-ignore: Z026
                    var scratch: [Log.payload_size]u8 = undefined;
                    var w: Io.Writer = .fixed(&scratch);
                    serializeEntry(
                        options.format,
                        .zero,
                        scope,
                        mapped,
                        mw.buffered(),
                        readTimestamp(options),
                        .{},
                        &w,
                    ) catch {}; // ziglint-ignore: Z026
                    return;
                }
            } else {
                requireInit("stdLogFn");
            }

            // Skip formatting the std.log message when the runtime
            // level filter will drop the entry anyway.
            if (@backingInt(mapped) > @backingInt(instance.level.load(.monotonic))) return;

            // A long argument leaves the head of the line: the failed
            // format keeps what fit, and the last three bytes become an
            // ellipsis so the cut is visible. A full fixed writer gives
            // exactly three back; `undo` does not bounds-check, so a
            // format that failed before writing gives back only what it
            // wrote.
            const ellipsis = "...";
            var buffer: [512]u8 = undefined;
            var w: Io.Writer = .fixed(&buffer);
            w.print(fmt, args) catch {
                w.undo(@min(ellipsis.len, w.end));
                w.writeAll(ellipsis) catch unreachable; // undo made room
            };
            instance.logFormatted(mapped, scope, w.buffered());
        }

        pub fn drain() void {
            requireInit("drain");
            instance.drain();
        }

        pub fn setLevel(level: Level) void {
            if (comptime builtin.is_test) {
                if (!initialized) {
                    test_level.store(level, .monotonic);
                    return;
                }
            } else {
                requireInit("setLevel");
            }
            instance.setLevel(level);
        }

        pub fn getLevel() Level {
            if (comptime builtin.is_test) {
                if (!initialized) return test_level.load(.monotonic);
            } else {
                requireInit("getLevel");
            }
            return instance.getLevel();
        }

        pub fn dropped() u64 {
            if (comptime builtin.is_test) {
                if (!initialized) return 0;
            } else {
                requireInit("dropped");
            }
            return instance.dropped();
        }

        pub fn hasUndrained() bool {
            requireInit("hasUndrained");
            return instance.hasUndrained();
        }

        pub fn pollFd() i32 {
            requireInit("pollFd");
            return instance.pollFd();
        }

        pub fn armDoorbell() void {
            requireInit("armDoorbell");
            instance.armDoorbell();
        }

        pub fn disarmDoorbell() void {
            requireInit("disarmDoorbell");
            instance.disarmDoorbell();
        }

        pub fn waitForData() bool {
            requireInit("waitForData");
            return instance.waitForData();
        }

        pub fn requestShutdown() void {
            requireInit("requestShutdown");
            instance.requestShutdown();
        }

        pub fn isShutdown() bool {
            requireInit("isShutdown");
            return instance.isShutdown();
        }

        /// The watchdog's path: one line, formatted into the caller's
        /// buffer, never queued.
        pub fn formatLine(
            comptime level: Level,
            msg: []const u8,
            args: anytype,
            buf: []u8,
        ) []const u8 {
            requireInit("formatLine");
            return instance.formatLine(level, msg, args, buf);
        }

        /// Wrap `bytes` so the serializer emits at most `max_bytes`
        /// encoded bytes on a UTF-8 codepoint boundary.
        pub fn limit(bytes: []const u8, max_bytes: usize) Limited {
            return .{ .bytes = bytes, .max_bytes = max_bytes };
        }

        /// The calling thread's cached timestamp, the same value the
        /// instance methods read.
        pub fn setTimestamp(ts: Io.Timestamp) void {
            thread_timestamp = ts;
        }

        /// Clear the calling thread's cached timestamp so later entries
        /// fall back to `Options.timestamp` (or `.real` when null).
        pub fn clearTimestamp() void {
            thread_timestamp = .zero;
        }

        /// Register the calling thread's identity in log output.
        pub fn setThreadId(id: u16) void {
            thread_id = id;
        }

        /// Clear the calling thread's identity.
        pub fn clearThreadId() void {
            thread_id = null;
        }
    };
}

/// The scoped wrapper for one `Logger` type: one pointer and the tag
/// baked into the methods. Built by `Logger.scoped`.
// ziglint-ignore: Z005 — matches std.log's scoped logger API.
fn ScopedLogger(comptime LoggerType: type, comptime scope: @EnumLiteral()) type {
    return struct {
        const Self = @This();

        logger: *LoggerType,

        pub fn panic(self: Self, comptime msg: []const u8, args: anytype) void {
            self.logger.panic(scope, msg, args);
        }

        pub fn err(self: Self, comptime msg: []const u8, args: anytype) void {
            self.logger.err(scope, msg, args);
        }

        pub fn warn(self: Self, comptime msg: []const u8, args: anytype) void {
            self.logger.warn(scope, msg, args);
        }

        pub fn info(self: Self, comptime msg: []const u8, args: anytype) void {
            self.logger.info(scope, msg, args);
        }

        pub fn debug(self: Self, comptime msg: []const u8, args: anytype) void {
            self.logger.debug(scope, msg, args);
        }

        pub fn trace(self: Self, comptime msg: []const u8, args: anytype) void {
            if (comptime !LoggerType.trace_enabled) return;
            self.logger.trace(scope, msg, args);
        }
    };
}

// Serialization: JSON and logfmt, chosen at compile time by `Options`.

fn serializeEntry(
    comptime format: Format,
    start: Io.Timestamp,
    comptime scope: ?@EnumLiteral(),
    comptime level: Level,
    msg: []const u8,
    ts: Io.Timestamp,
    args: anytype,
    w: *Io.Writer,
) Io.Writer.Error!void {
    return switch (format) {
        .json => serializeJson(scope, level, msg, ts, args, w),
        .logfmt => serializeLogfmt(start, scope, level, msg, ts, args, w),
    };
}

/// JSON: {"time":1737907200000,"level":"info","scope":"server","tid":1,
/// "message":"active","slot":12}
fn serializeJson(
    comptime scope: ?@EnumLiteral(),
    comptime level: Level,
    msg: []const u8,
    ts: Io.Timestamp,
    args: anytype,
    w: *Io.Writer,
) Io.Writer.Error!void {
    const level_and_scope = comptime ",\"level\":" ++ jsonx.comptimeString(@tagName(level)) ++
        if (scope) |s| ",\"scope\":" ++ jsonx.comptimeString(@tagName(s)) else "";

    try w.writeAll("{\"time\":");
    try writeDecimal(w, timestampToMillis(ts));
    if (thread_id) |tid| {
        try w.writeAll(comptime level_and_scope ++ ",\"tid\":");
        try writeDecimal(w, tid);
        try w.writeAll(",\"message\":");
    } else {
        try w.writeAll(comptime level_and_scope ++ ",\"message\":");
    }
    try jsonx.writeString(w, msg);

    const args_info = @typeInfo(@TypeOf(args)).@"struct";
    inline for (args_info.field_names) |field_name| {
        try w.writeAll(comptime "," ++ jsonx.comptimeString(field_name) ++ ":");
        try writeJsonValue(w, @field(args, field_name));
    }

    try w.writeByte('}');
}

/// Write a value in JSON form directly to `w`. Common field types take
/// zero-overhead direct paths; strings and format methods go through
/// `stdx.json`; nested structs, floats, and non-byte slices fall back
/// to `std.json.Stringify`.
fn writeJsonValue(w: *Io.Writer, value: anytype) Io.Writer.Error!void {
    const T = @TypeOf(value);
    const type_info = @typeInfo(T);
    if (T == Limited) {
        try jsonx.writeStringLimited(w, value.bytes, value.max_bytes);
    } else if (type_info == .optional) {
        if (value) |v| {
            try writeJsonValue(w, v);
        } else {
            try w.writeAll("null");
        }
    } else if (comptime hasFormatMethod(T)) {
        try writeJsonFormatted(w, value);
    } else if (type_info == .bool) {
        try w.writeAll(if (value) "true" else "false");
    } else if (type_info == .null) {
        try w.writeAll("null");
    } else if (type_info == .int or type_info == .comptime_int) {
        try writeDecimal(w, value);
    } else if (type_info == .@"union" and type_info.@"union".tag_type != null) {
        try writeJsonEnum(w, @as(type_info.@"union".tag_type.?, value));
    } else if (type_info == .@"enum") {
        try writeJsonEnum(w, value);
    } else if (type_info == .enum_literal) {
        try w.writeAll(comptime jsonx.comptimeString(@tagName(value)));
    } else if (type_info == .error_set) {
        try jsonx.writeString(w, @errorName(value));
    } else if (type_info == .pointer and !comptime isStringLike(T)) {
        try w.writeAll("\"0x");
        try w.printInt(@intFromPtr(value), 16, .lower, .{});
        try w.writeByte('"');
    } else if (type_info == .pointer and comptime isStringLike(T)) {
        try jsonx.writeString(w, value);
    } else if (type_info == .array and type_info.array.child == u8) {
        try jsonx.writeString(w, &value);
    } else {
        var jw: json.Stringify = .{ .writer = w, .options = .{} };
        try jw.write(value);
    }
}

/// Fast millisecond conversion: Unix timestamps within ±292 years of
/// the epoch fit in `i64` nanoseconds, avoiding 96-bit division.
inline fn timestampToMillis(ts: Io.Timestamp) i64 {
    const ns = ts.nanoseconds;
    if (ns >= math.minInt(i64) and ns <= math.maxInt(i64)) {
        return @divTrunc(@as(i64, @intCast(ns)), time.ns_per_ms);
    }
    return ts.toMilliseconds();
}

fn writeJsonEnum(w: *Io.Writer, value: anytype) Io.Writer.Error!void {
    const T = @TypeOf(value);
    const info = @typeInfo(T).@"enum";
    if (comptime info.mode == .exhaustive) {
        const tag = @tagName(value);
        if (comptime enumTagsPlain(T)) {
            if (w.buffer.len - w.end >= tag.len + 2) {
                const dst = w.buffer[w.end..];
                dst[0] = '"';
                @memcpy(dst[1 .. 1 + tag.len], tag);
                dst[1 + tag.len] = '"';
                w.end += tag.len + 2;
                return;
            }
            try w.writeByte('"');
            try w.writeAll(tag);
            try w.writeByte('"');
        } else {
            try jsonx.writeString(w, tag);
        }
        return;
    }
    inline for (info.field_names, info.field_values) |name, val| {
        if (val == @backingInt(value)) {
            try w.writeAll(comptime jsonx.comptimeString(name));
            return;
        }
    }
    try w.writeByte('"');
    try writeDecimal(w, @backingInt(value));
    try w.writeByte('"');
}

fn writeDecimal(w: *Io.Writer, value: anytype) Io.Writer.Error!void {
    const T = @TypeOf(value);
    if (T == comptime_int) {
        try w.writeAll(comptime std.fmt.comptimePrint("{d}", .{value}));
        return;
    }
    const info = @typeInfo(T).int;
    const min_bits = comptime @max(info.bits, 8);
    const U = @Int(.unsigned, min_bits);
    var a: U = @abs(value);
    // 40 bytes covers i128 (-170141183460469231731687303715884105728).
    var buf: [if (min_bits <= 64) 21 else 40]u8 = undefined;
    var index: usize = buf.len;
    while (a >= 100) : (a = @divTrunc(a, 100)) {
        index -= 2;
        buf[index..][0..2].* = std.fmt.digits2(@intCast(a % 100));
    }
    if (a < 10) {
        index -= 1;
        buf[index] = '0' + @as(u8, @intCast(a));
    } else {
        index -= 2;
        buf[index..][0..2].* = std.fmt.digits2(@intCast(a));
    }
    if (info.signedness == .signed and value < 0) {
        index -= 1;
        buf[index] = '-';
    }
    const slice = buf[index..];
    if (w.buffer.len - w.end >= slice.len) {
        @memcpy(w.buffer[w.end .. w.end + slice.len], slice);
        w.end += slice.len;
        return;
    }
    try w.writeAll(slice);
}

fn enumTagsPlain(comptime T: type) bool {
    const names = @typeInfo(T).@"enum".field_names;
    inline for (names) |name| {
        if (!mem.eql(u8, comptime jsonx.comptimeString(name), "\"" ++ name ++ "\"")) {
            return false;
        }
    }
    return true;
}

fn writeJsonFormatted(w: *Io.Writer, value: anytype) Io.Writer.Error!void {
    var buf: [64]u8 = undefined;
    var escaper: jsonx.StringWriter = .init(w, &buf);
    try value.format(&escaper.writer);
    try escaper.finish();
}

/// Returns true when `T` declares its own `format`, the `{f}` dispatch.
/// Call it behind `comptime`: a plain call is a runtime bool, and the
/// branch body would then be analyzed for every type.
fn hasFormatMethod(comptime T: type) bool {
    return switch (@typeInfo(T)) {
        .@"struct", .@"union", .@"enum" => @hasDecl(T, "format"),
        else => false,
    };
}

/// Returns true for pointer types that represent strings.
fn isStringLike(comptime T: type) bool {
    const ptr = @typeInfo(T).pointer;
    if (ptr.size == .slice and ptr.child == u8) return true;
    if (ptr.size == .one) {
        const child = @typeInfo(ptr.child);
        if (child == .array and child.array.child == u8) return true;
    }
    return false;
}

/// Write an enum value as its declared tag name, or its backing number
/// when the non-exhaustive enum does not name it. `@tagName` panics on
/// those.
fn writeEnumTag(w: *Io.Writer, value: anytype) Io.Writer.Error!void {
    const info = @typeInfo(@TypeOf(value)).@"enum";
    inline for (info.field_names, info.field_values) |name, val| {
        if (val == @backingInt(value)) return w.writeAll(name);
    }
    try w.print("{d}", .{@backingInt(value)});
}

// The logfmt dev format takes its ANSI codes from `term.Style`.
const ansi = struct {
    const reset = term.reset;
    const bold = term.Style.bold.escape();
    const dim = term.Style.dim.escape();

    fn levelColor(comptime level: Level) term.Style {
        return switch (level) {
            .panic => .bold_red,
            .@"error" => .red,
            .warn => .yellow,
            .info => .green,
            .debug => .cyan,
            .trace => .magenta,
        };
    }
};

/// logfmt dev format: `+  12.345ms INF scope=server active slot=12`
fn serializeLogfmt(
    start: Io.Timestamp,
    comptime scope: ?@EnumLiteral(),
    comptime level: Level,
    msg: []const u8,
    ts: Io.Timestamp,
    args: anytype,
    w: *Io.Writer,
) Io.Writer.Error!void {
    const elapsed = start.durationTo(ts);
    const elapsed_us: u64 = @intCast(@max(0, elapsed.toMicroseconds()));
    const elapsed_ms: u64 = @intCast(@max(0, elapsed.toMilliseconds()));
    const elapsed_us_frac = elapsed_us % time.us_per_ms;

    // Padded relative timestamp, microsecond precision.
    try w.print(ansi.dim ++ "+{d:>4}.{d:0>3}ms" ++ ansi.reset ++ " ", .{
        elapsed_ms,
        elapsed_us_frac,
    });

    // Colored level abbreviation.
    try w.writeAll(comptime ansi.levelColor(level).escape() ++ level.abbrev() ++ ansi.reset);

    if (scope) |s| {
        try w.writeAll(" " ++ ansi.dim ++ "scope=" ++ ansi.reset ++ @tagName(s));
    }
    if (thread_id) |tid| {
        try w.print(" " ++ ansi.dim ++ "tid=" ++ ansi.reset ++ "{d}", .{tid});
    }

    // Bold message.
    try w.writeAll(" " ++ ansi.bold);
    try w.writeAll(msg);
    try w.writeAll(ansi.reset);

    // Key=value pairs, dim keys.
    const args_info = @typeInfo(@TypeOf(args)).@"struct";
    inline for (args_info.field_names) |field_name| {
        try w.writeAll(" " ++ ansi.dim ++ field_name ++ "=" ++ ansi.reset);
        try writeLogfmtValue(w, @field(args, field_name));
    }
}

fn writeLogfmtValue(w: *Io.Writer, value: anytype) Io.Writer.Error!void {
    const T = @TypeOf(value);
    switch (@typeInfo(T)) {
        .optional => {
            if (value) |v| {
                try writeLogfmtValue(w, v);
            } else {
                try w.writeAll("null");
            }
        },
        .@"struct", .@"union" => {
            if (T == Limited) {
                try jsonx.writeStringLimited(w, value.bytes, value.max_bytes);
            } else if (@hasDecl(T, "format")) {
                try value.format(w);
            } else if (@typeInfo(T) == .@"union" and @typeInfo(T).@"union".tag_type != null) {
                try w.writeAll(@tagName(value));
            } else {
                try w.print("{any}", .{value});
            }
        },
        .pointer => {
            if (comptime isStringLike(T)) {
                try jsonx.writeString(w, value);
            } else {
                try w.print("0x{x}", .{@intFromPtr(value)});
            }
        },
        .array => |arr| {
            if (arr.child == u8) {
                try jsonx.writeString(w, &value);
            } else {
                try w.print("{any}", .{value});
            }
        },
        .@"enum" => {
            if (@hasDecl(T, "format")) {
                try value.format(w);
            } else {
                try writeEnumTag(w, value);
            }
        },
        else => {
            try w.print("{any}", .{value});
        },
    }
}

const test_format: Options = .{ .format = .json, .ring = .{ .slot_size = 640, .wake = .none } };
const TestLog = Logger(test_format);

fn testLogger(sink: *Io.Writer, level: Level) !TestLog {
    var logger: TestLog = undefined;
    try logger.init(testing.allocator, testing.io, 8, .{ .sink = sink, .level = level });
    return logger;
}

test "serializeJson field order and quoting" {
    var buffer: [512]u8 = undefined;
    var w: Io.Writer = .fixed(&buffer);
    try serializeJson(.server, .info, "active", .fromNanoseconds(1737907200123 * time.ns_per_ms), .{
        .slot = 12,
        .cipher = "AES_128_GCM",
    }, &w);
    // No worker registered: the tid field is absent.
    try testing.expectEqualStrings(
        "{\"time\":1737907200123,\"level\":\"info\",\"scope\":\"server\",\"message\":\"active\"," ++
            "\"slot\":12,\"cipher\":\"AES_128_GCM\"}",
        w.buffered(),
    );
}

test "serializeJson includes tid once the thread registers" {
    setThreadId(3);
    defer clearThreadId();

    var buffer: [512]u8 = undefined;
    var w: Io.Writer = .fixed(&buffer);
    try serializeJson(null, .@"error", "backend connect failed", .zero, .{
        .errno = "ECONNREFUSED",
    }, &w);
    try testing.expect(mem.find(u8, w.buffered(), "\"tid\":3") != null);
}

test "serializeLogfmt shape: elapsed, level, scope, message, pairs" {
    const start: Io.Timestamp = .fromNanoseconds(1_000_000 * time.ns_per_us);
    var buffer: [512]u8 = undefined;
    var w: Io.Writer = .fixed(&buffer);
    const ts: Io.Timestamp = .fromNanoseconds(1_012_345 * time.ns_per_us);
    try serializeLogfmt(start, .splice, .warn, "out empty", ts, .{ .slot = 4 }, &w);
    const line = w.buffered();
    // Elapsed 12_345µs -> "+  12.345ms" (ms count width-4 right-aligned).
    try testing.expect(mem.find(u8, line, "+  12.345ms") != null);
    try testing.expect(mem.find(u8, line, "WRN") != null);
    // Dim keys and ANSI resets interleave, so assert the exact fragments.
    try testing.expect(mem.find(u8, line, ansi.dim ++ "scope=" ++ ansi.reset ++ "splice") != null);
    try testing.expect(mem.find(u8, line, ansi.bold ++ "out empty" ++ ansi.reset) != null);
    try testing.expect(mem.find(u8, line, ansi.dim ++ "slot=" ++ ansi.reset ++ "4") != null);
}

test "level filter drops less severe entries at runtime" {
    var buf: [512]u8 = undefined;
    var w: Io.Writer = .fixed(&buf);
    var logger = try testLogger(&w, .warn);
    defer logger.deinit(testing.allocator);

    logger.info(null, "dropped by filter", .{});
    logger.warn(null, "warn passes", .{ .code = 1 });

    logger.drain();
    const out = w.buffered();
    try testing.expect(mem.find(u8, out, "dropped by filter") == null);
    try testing.expect(mem.find(u8, out, "warn passes") != null);
}

test "info through the ring drains newline-terminated entries" {
    var buf: [512]u8 = undefined;
    var w: Io.Writer = .fixed(&buf);
    var logger = try testLogger(&w, .info);
    defer logger.deinit(testing.allocator);

    setTimestamp(.fromNanoseconds(1737907200123 * time.ns_per_ms));
    defer setTimestamp(.zero);

    logger.info(null, "listening", .{ .port = 6666 });
    logger.scoped(.server).info("active", .{ .slot = 9 });

    logger.drain();
    const out = w.buffered();
    // Entries land newline-terminated (drain-side newline), and the
    // exact bytes are the format's.
    try testing.expectEqualStrings(
        "{\"time\":1737907200123,\"level\":\"info\",\"message\":\"listening\",\"port\":6666}\n" ++
            "{\"time\":1737907200123,\"level\":\"info\",\"scope\":\"server\"," ++
            "\"message\":\"active\",\"slot\":9}\n",
        out,
    );

    // A second drain with nothing new produces nothing.
    const before = w.buffered().len;
    logger.drain();
    try testing.expect(before == w.buffered().len);
}

test "the entry the drain reads is the entry the ring holds" {
    // Layering: the logger has no buffer of its own, so the primitive
    // sees exactly the bytes the consumer reads.
    var buf: [512]u8 = undefined;
    var w: Io.Writer = .fixed(&buf);
    var logger = try testLogger(&w, .info);
    defer logger.deinit(testing.allocator);

    setTimestamp(.fromNanoseconds(1 * time.ns_per_s));
    defer setTimestamp(.zero);

    logger.info(.server, "listening", .{});
    try testing.expectEqual(1, logger.ring.head());
    const entry = logger.ring.read(0).?;
    try testing.expectEqualStrings(
        "{\"time\":1000,\"level\":\"info\",\"scope\":\"server\",\"message\":\"listening\"}",
        entry.payload,
    );
    logger.drain();
    try testing.expectEqualStrings(
        "{\"time\":1000,\"level\":\"info\",\"scope\":\"server\",\"message\":\"listening\"}\n",
        w.buffered(),
    );
}

test "a full ring refuses the new entries, and the drain stays in order" {
    var buf: [1024]u8 = undefined;
    var w: Io.Writer = .fixed(&buf);
    var logger: TestLog = undefined;
    try logger.init(testing.allocator, testing.io, 2, .{ .sink = &w, .level = .debug });
    defer logger.deinit(testing.allocator);

    logger.info(null, "line zero", .{});
    logger.info(null, "line one", .{});
    // The two slots hold undrained entries: every claim after them is
    // refused, and a refused claim burns no position.
    for (0..6) |i| logger.info(null, "line {d}", .{ .i = i });
    try testing.expectEqual(6, logger.dropped());

    logger.drain();
    // The two committed lines, in order; nothing vanishes.
    try testing.expect(mem.find(u8, w.buffered(), "line zero") != null);
    try testing.expect(mem.find(u8, w.buffered(), "line one") != null);
    // Every line is delivered or refused: the counts close the total.
    try testing.expectEqual(8, logger.ring.head() + logger.dropped());
    logger.drain();
    try testing.expectEqual(6, logger.dropped());
}

test "long entry overflows its slot as a truncation marker, not garbage" {
    var buf: [512]u8 = undefined;
    var w: Io.Writer = .fixed(&buf);
    var logger = try testLogger(&w, .debug);
    defer logger.deinit(testing.allocator);

    // 620 + field name + envelope exceeds the 632-byte payload.
    var long_field: [620]u8 = @splat('x');
    logger.info(null, "big", .{ .blob = &long_field });

    logger.drain();
    try testing.expect(mem.find(u8, w.buffered(), "log entry truncated") != null);
}

test "invalid UTF-8 stays a JSON string and is replaced, not encoded as integers" {
    var buffer: [256]u8 = undefined;
    var w: Io.Writer = .fixed(&buffer);
    const bad = "ok\xffbad";
    try serializeJson(.crypto, .info, "payload", .zero, .{ .bytes = bad }, &w);
    try testing.expect(mem.find(u8, w.buffered(), "\\uFFFD") != null);
    try testing.expect(mem.find(u8, w.buffered(), "[") == null);
}

test "writeJsonValue emits format-method values as quoted strings" {
    const Addr = struct {
        const Self = @This();

        port: u16,

        // {f} dispatch calls this from std's printer, so pub is mandatory;
        // the "exposed" type is this file-local fixture itself.
        pub fn format(self: Self, w: *Io.Writer) Io.Writer.Error!void {
            try w.print("127.0.0.1:{d}", .{self.port});
        }
    };

    var addr_buf: [128]u8 = undefined;
    var addr_w: Io.Writer = .fixed(&addr_buf);
    const addr: Addr = .{ .port = 5432 };
    try writeJsonValue(&addr_w, addr);
    try testing.expectEqualStrings("\"127.0.0.1:5432\"", addr_w.buffered());

    // Optional values serialize as their payload or null.
    var opt_buf: [16]u8 = undefined;
    var opt_w: Io.Writer = .fixed(&opt_buf);
    const maybe: ?u8 = null;
    try writeJsonValue(&opt_w, maybe);
    try testing.expectEqualStrings("null", opt_w.buffered());
}

test "formatLine renders one line without the ring" {
    var buf: [128]u8 = undefined;
    var sink: Io.Writer = .fixed(&buf);
    var logger = try testLogger(&sink, .info);
    defer logger.deinit(testing.allocator);

    var line_buf: [128]u8 = undefined;
    const line = logger.formatLine(.warn, "closing", .{ .reason = "deadline" }, &line_buf);
    try testing.expectStringEndsWith(line, "\n");
    try testing.expect(mem.find(u8, line, "closing") != null);
    try testing.expect(mem.find(u8, line, "\"reason\":\"deadline\"") != null);
    // The entry never entered the ring.
    try testing.expectEqual(0, logger.ring.head());
}

test "the hook stands in an ellipsis when a formatter fails before writing" {
    // A `{f}` argument that fails without producing bytes leaves the
    // writer empty; the hook still names the line as cut. `undo` is
    // unchecked, so this is the case the `@min` in the truncation path
    // exists for.
    const Boom = struct {
        const Self = @This();

        pub fn format(self: Self, w: *Io.Writer) Io.Writer.Error!void {
            _ = self;
            _ = w;
            return error.WriteFailed;
        }
    };

    const log = Singleton(test_format);
    var buf: [512]u8 = undefined;
    var w: Io.Writer = .fixed(&buf);
    try log.init(testing.allocator, testing.io, 8, .{ .sink = &w, .level = .debug });
    defer log.deinit(testing.allocator);

    setTimestamp(.fromNanoseconds(1 * time.ns_per_s));
    defer setTimestamp(.zero);

    log.stdLogFn(.info, .hook, "{f}", .{Boom{}});
    log.drain();
    try testing.expect(mem.find(u8, w.buffered(), "\"message\":\"...\"") != null);
}

test "formatLine cuts an overlong entry and keeps the newline last" {
    var buf: [128]u8 = undefined;
    var sink: Io.Writer = .fixed(&buf);
    var logger = try testLogger(&sink, .info);
    defer logger.deinit(testing.allocator);

    var long: [400]u8 = @splat('z');
    var line_buf: [64]u8 = undefined;
    const line = logger.formatLine(.warn, "big", .{ .blob = &long }, &line_buf);
    // The entry filled the buffer, so the last byte came back for the
    // newline: a cut line is full, never empty.
    try testing.expectEqual(line_buf.len, line.len);
    try testing.expectEqual(@as(u8, '\n'), line[line.len - 1]);
}

test "singleton drains to its sink and forwards std.log through the hook" {
    const log = Singleton(test_format);

    var buf: [1024]u8 = undefined;
    var w: Io.Writer = .fixed(&buf);
    try log.init(testing.allocator, testing.io, 8, .{ .sink = &w, .level = .debug });
    defer log.deinit(testing.allocator);

    setTimestamp(.fromNanoseconds(1737907200123 * time.ns_per_ms));
    defer setTimestamp(.zero);

    log.info("listening", .{ .port = 5432 });
    log.scoped(.server).info("active", .{});
    // std.log's own call site, through the hook.
    log.stdLogFn(.warn, .server, "queue full: {d}", .{7});

    log.drain();
    const out = w.buffered();
    try testing.expect(mem.find(u8, out, "\"message\":\"listening\",\"port\":5432") != null);
    try testing.expect(mem.find(u8, out, "\"scope\":\"server\",\"message\":\"active\"") != null);
    try testing.expect(mem.find(
        u8,
        out,
        "\"level\":\"warn\",\"scope\":\"server\",\"message\":\"queue full: 7\"",
    ) != null);
}

test "the std.log hook truncates a long message and marks it" {
    const log = Singleton(test_format);

    var buf: [2048]u8 = undefined;
    var w: Io.Writer = .fixed(&buf);
    try log.init(testing.allocator, testing.io, 8, .{ .sink = &w, .level = .debug });
    defer log.deinit(testing.allocator);

    setTimestamp(.fromNanoseconds(1 * time.ns_per_s));
    defer setTimestamp(.zero);

    var long: [800]u8 = @splat('y');
    log.stdLogFn(.info, .hook, "{s}", .{&long});

    log.drain();
    const out = w.buffered();
    // The failed format keeps the head of the message, and the marker
    // says the line was cut.
    try testing.expect(mem.find(u8, out, "\"message\":\"yyy") != null);
    try testing.expectStringEndsWith(out, "...\"}\n");
    try testing.expect(out.len < 800);
}

test "disabled trace compiles out before inspecting arguments" {
    var buf: [256]u8 = undefined;
    var w: Io.Writer = .fixed(&buf);
    var logger = try testLogger(&w, .trace);
    defer logger.deinit(testing.allocator);

    // Non-struct args would fail field reflection if trace were active.
    logger.trace(null, "skipped", 42);
    logger.scoped(.wire).trace("skipped", "not a struct");
    const singleton = Singleton(test_format);
    singleton.trace("skipped", 42);
    singleton.scoped(.wire).trace("skipped", 42);

    logger.drain();
    try testing.expectEqual(0, w.buffered().len);
    try testing.expectEqual(0, logger.ring.head());

    const TraceLog = Logger(.{
        .format = .json,
        .trace = true,
        .ring = .{ .slot_size = 640, .wake = .none },
    });
    var trace_logger: TraceLog = undefined;
    try trace_logger.init(testing.allocator, testing.io, 8, .{ .sink = &w, .level = .trace });
    defer trace_logger.deinit(testing.allocator);

    trace_logger.trace(.wire, "frame", .{ .len = 16 });
    trace_logger.drain();
    try testing.expect(mem.find(u8, w.buffered(), "\"level\":\"trace\"") != null);
    try testing.expect(mem.find(u8, w.buffered(), "\"len\":16") != null);
}

test "limit caps serialized bytes on a UTF-8 codepoint boundary" {
    // 3-byte euro sign after 2 ASCII bytes: 4-byte cap stops before it,
    // 5-byte cap includes it.
    var buf: [256]u8 = undefined;
    var w: Io.Writer = .fixed(&buf);
    try writeJsonValue(&w, limit("ab\xe2\x82\xacz", 4));
    try testing.expectEqualStrings("\"ab\"", w.buffered());

    w = .fixed(&buf);
    try writeJsonValue(&w, limit("ab\xe2\x82\xacz", 5));
    try testing.expectEqualStrings("\"ab\xe2\x82\xac\"", w.buffered());

    // Multi-codepoint UTF-8 span: 2-byte é + 3-byte € after 2 ASCII
    // bytes; a 5-byte cap keeps é (4 bytes) and stops before €.
    w = .fixed(&buf);
    try writeJsonValue(&w, limit("ab\xc3\xa9\xe2\x82\xac", 5));
    try testing.expectEqualStrings("\"ab\xc3\xa9\"", w.buffered());

    // Control characters expand to 6 bytes (\u0000): an 8-byte cap
    // admits one and stops before the second.
    w = .fixed(&buf);
    try writeJsonValue(&w, limit("\x00\x00", 8));
    try testing.expectEqualStrings("\"\\u0000\"", w.buffered());

    // Invalid UTF-8 counts as 6 bytes (\uFFFD).
    w = .fixed(&buf);
    try writeJsonValue(&w, limit("\xff\xff", 7));
    try testing.expectEqualStrings("\"\\uFFFD\"", w.buffered());

    // logfmt stops on the same UTF-8 codepoint boundary.
    w = .fixed(&buf);
    try writeLogfmtValue(&w, limit("ab\xe2\x82\xacz", 4));
    try testing.expectEqualStrings("\"ab\"", w.buffered());

    w = .fixed(&buf);
    try writeLogfmtValue(&w, limit("ab\xe2\x82\xacz", 5));
    try testing.expectEqualStrings("\"ab\xe2\x82\xac\"", w.buffered());
}

test "format-method values escape hostile bytes and split UTF-8 in JSON" {
    const Hostile = struct {
        const Self = @This();

        raw: []const u8,

        pub fn format(self: Self, w: *Io.Writer) Io.Writer.Error!void {
            // Write one byte at a time so multibyte UTF-8 straddles the
            // internal 64-byte buffer boundary of JsonStringWriter.
            for (self.raw) |b| try w.writeByte(b);
        }
    };

    // Pad past 64 bytes so the multibyte and invalid sequences cross a
    // drain boundary.
    const prefix: [63]u8 = @splat('a');
    const raw = prefix ++ "\xf0\x9f\xe2\x82\xac\"\\\n\x01\xe2A".*;

    var buf: [512]u8 = undefined;
    var w: Io.Writer = .fixed(&buf);
    try serializeJson(.http, .warn, "bad header", .zero, .{
        .val = Hostile{ .raw = &raw },
    }, &w);

    const expected_val =
        "\"val\":\"" ++ &prefix ++ "\\uFFFD\\uFFFD\xe2\x82\xac\\\"\\\\\\n\\u0001\\uFFFDA\"";
    try testing.expect(mem.find(u8, w.buffered(), expected_val) != null);

    // The full line must remain valid JSON.
    const parsed = try json.parseFromSlice(json.Value, testing.allocator, w.buffered(), .{});
    defer parsed.deinit();
    try testing.expectEqualStrings("bad header", parsed.value.object.get("message").?.string);
}

test "uninitialized singleton in tests exercises serializers without leaking" {
    const Counter = struct {
        const Self = @This();

        calls: *usize,

        pub fn format(self: Self, w: *Io.Writer) Io.Writer.Error!void {
            self.calls.* += 1;
            try w.writeAll("ok");
        }
    };

    // Distinct options so this singleton is never initialized by other tests.
    const UninitLog = Singleton(.{
        .format = .json,
        .ring = .{ .slot_size = 512, .wake = .none },
    });

    var calls: usize = 0;
    UninitLog.info("uninit direct", .{ .c = Counter{ .calls = &calls } });
    UninitLog.scoped(.net).warn("uninit scoped", .{ .c = Counter{ .calls = &calls } });
    UninitLog.stdLogFn(.info, .std_test, "uninit hook {f}", .{Counter{ .calls = &calls }});
    try testing.expectEqual(3, calls);

    // Uninitialized test-mode respects the runtime level filter and
    // reports zero drops.
    try testing.expectEqual(Level.info, UninitLog.getLevel());
    try testing.expectEqual(0, UninitLog.dropped());
    UninitLog.debug("filtered out", .{ .c = Counter{ .calls = &calls } });
    UninitLog.stdLogFn(.debug, .std_test, "filtered {f}", .{Counter{ .calls = &calls }});
    try testing.expectEqual(3, calls);

    UninitLog.setLevel(.debug);
    defer UninitLog.setLevel(.info);
    try testing.expectEqual(Level.debug, UninitLog.getLevel());
    UninitLog.debug("now runs", .{ .c = Counter{ .calls = &calls } });
    try testing.expectEqual(4, calls);
}

test "Options.timestamp supplies cold-thread time and logfmt start" {
    const MockClock = struct {
        var now_ns: i96 = 1_000_000 * time.ns_per_us;

        fn read() Io.Timestamp {
            return .fromNanoseconds(now_ns);
        }
    };

    const CustomLogfmt = Logger(.{
        .format = .logfmt,
        .ring = .{ .slot_size = 512, .wake = .none },
        .timestamp = MockClock.read,
    });

    MockClock.now_ns = 1_000_000 * time.ns_per_us;
    var buf: [512]u8 = undefined;
    var w: Io.Writer = .fixed(&buf);
    var logger: CustomLogfmt = undefined;
    try logger.init(testing.allocator, testing.io, 8, .{ .sink = &w, .level = .info });
    defer logger.deinit(testing.allocator);

    // Cold thread reads MockClock.read (12.345ms after init start).
    clearTimestamp();
    MockClock.now_ns = 1_012_345 * time.ns_per_us;
    logger.info(.clock, "cold", .{});

    // Cached thread timestamp overrides the fallback while sharing the
    // same start time base (25.000ms after init start).
    setTimestamp(.fromNanoseconds(1_025_000 * time.ns_per_us));
    defer clearTimestamp();
    logger.info(.clock, "warm", .{});

    logger.drain();
    const out = w.buffered();
    try testing.expect(mem.find(u8, out, "+  12.345ms") != null);
    try testing.expect(mem.find(u8, out, "+  25.000ms") != null);
}

test "exhaustive and non-exhaustive enums serialize by tag or backing int" {
    const TestMode = enum(u8) { direct = 1, pooled = 2, _ };
    const known: TestMode = .pooled;
    const unknown: TestMode = @fromBackingInt(99);

    var buf: [256]u8 = undefined;
    var w: Io.Writer = .fixed(&buf);
    try serializeJson(null, .info, "route", .zero, .{ .a = known, .b = unknown }, &w);
    try testing.expect(mem.find(u8, w.buffered(), "\"a\":\"pooled\",\"b\":\"99\"") != null);

    w = .fixed(&buf);
    try serializeLogfmt(.zero, null, .info, "route", .zero, .{ .a = known, .b = unknown }, &w);
    try testing.expect(mem.find(u8, w.buffered(), "a=" ++ ansi.reset ++ "pooled") != null);
    try testing.expect(mem.find(u8, w.buffered(), "b=" ++ ansi.reset ++ "99") != null);
}

test "direct JSON serializer handles primitives, errors, arrays, and escaped keys" {
    const Tagged = union(enum) { hit: u32, miss: void };
    const tagged: Tagged = .{ .hit = 7 };
    const err_val: anyerror = error.ConnectionResetByPeer;
    const raw_bytes: [4]u8 = .{ 'a', 'b', 0xff, 'c' };
    var sentinel: u8 = 0;

    var buf: [512]u8 = undefined;
    var w: Io.Writer = .fixed(&buf);
    try serializeJson(.@"my\"scope", .info, "types", .fromNanoseconds(-1500 * time.ns_per_ms), .{
        .flag = true,
        .off = false,
        .empty = null,
        .neg = @as(i64, -9007199254740993),
        .ct = 42,
        .lit = .ready,
        .err = err_val,
        .tag = tagged,
        .arr = raw_bytes,
        .ptr = &sentinel,
        .ratio = @as(f64, 1.5),
        .@"k\"1" = "v",
    }, &w);

    const parsed = try json.parseFromSlice(json.Value, testing.allocator, w.buffered(), .{});
    defer parsed.deinit();
    const obj = parsed.value.object;
    try testing.expectEqual(@as(i64, -1500), obj.get("time").?.integer);
    try testing.expectEqualStrings("my\"scope", obj.get("scope").?.string);
    try testing.expectEqual(true, obj.get("flag").?.bool);
    try testing.expectEqual(false, obj.get("off").?.bool);
    try testing.expect(obj.get("empty").? == .null);
    try testing.expectEqual(@as(i64, -9007199254740993), obj.get("neg").?.integer);
    try testing.expectEqual(@as(i64, 42), obj.get("ct").?.integer);
    try testing.expectEqualStrings("ready", obj.get("lit").?.string);
    try testing.expectEqualStrings("ConnectionResetByPeer", obj.get("err").?.string);
    try testing.expectEqualStrings("hit", obj.get("tag").?.string);
    try testing.expectEqualStrings("ab\u{FFFD}c", obj.get("arr").?.string);
    try testing.expectStringStartsWith(obj.get("ptr").?.string, "0x");
    try testing.expectEqual(@as(f64, 1.5), obj.get("ratio").?.float);
    try testing.expectEqualStrings("v", obj.get("k\"1").?.string);
}

test "logfmt escapes hostile strings and prints non-byte array pointers as addresses" {
    const nums: [2]u32 = .{ 1, 2 };
    var buf: [512]u8 = undefined;
    var w: Io.Writer = .fixed(&buf);
    try serializeLogfmt(.zero, .dev, .warn, "escaped", .zero, .{
        .raw = "a\"b\\c\n\x1b[31m\xff",
        .capped = limit("a\"b\xe2\x82\xac", 5),
        .ptr = &nums,
    }, &w);

    const line = w.buffered();
    try testing.expect(mem.find(u8, line, "\"a\\\"b\\\\c\\n\\u001b[31m\\uFFFD\"") != null);
    try testing.expect(mem.find(u8, line, "\"a\\\"b\"") != null);
    try testing.expect(mem.find(u8, line, "ptr=" ++ ansi.reset ++ "0x") != null);
}

test "eventfd wake delivers lines across a poll loop" {
    const EventLog = Logger(.{
        .format = .json,
        .ring = .{ .slot_size = 512, .wake = .eventfd },
    });

    var sink_buf: [4096]u8 = undefined;
    var sink: Io.Writer = .fixed(&sink_buf);
    var logger: EventLog = undefined;
    try logger.init(testing.allocator, testing.io, 16, .{ .sink = &sink, .level = .info });
    defer logger.deinit(testing.allocator);

    const count = 8;
    const producer: Thread = try .spawn(.{}, struct {
        fn run(l: *EventLog) void {
            for (0..count) |i| {
                l.info(.worker, "tick", .{ .n = i });
            }
        }
    }.run, .{&logger});

    var drained: usize = 0;
    while (drained < count) {
        logger.armDoorbell();
        if (!logger.hasUndrained()) {
            var pfd = [_]linux.pollfd{.{
                .fd = logger.pollFd(),
                .events = linux.POLL.IN,
                .revents = 0,
            }};
            _ = linux.poll(&pfd, pfd.len, 1000);
        }
        logger.disarmDoorbell();
        logger.drain();
        drained = mem.countScalar(u8, sink.buffered(), '\n');
    }

    producer.join();
    logger.drain();
    try testing.expectEqual(count, mem.countScalar(u8, sink.buffered(), '\n'));
    try testing.expectEqual(0, logger.dropped());
}

test "futex wake parks a consumer thread until data or shutdown" {
    const FutexLog = Logger(.{
        .format = .json,
        .ring = .{ .slot_size = 512, .wake = .futex },
    });

    var sink_buf: [4096]u8 = undefined;
    var sink: Io.Writer = .fixed(&sink_buf);
    var logger: FutexLog = undefined;
    try logger.init(testing.allocator, testing.io, 16, .{ .sink = &sink, .level = .info });
    defer logger.deinit(testing.allocator);

    const consumer: Thread = try .spawn(.{}, struct {
        fn run(l: *FutexLog) void {
            while (l.waitForData()) {
                l.drain();
            }
            l.drain();
        }
    }.run, .{&logger});

    const count = 12;
    for (0..count) |i| {
        logger.info(.worker, "job", .{ .id = i });
    }
    try testing.expect(!logger.isShutdown());
    logger.requestShutdown();
    try testing.expect(logger.isShutdown());
    consumer.join();

    try testing.expectEqual(count, mem.countScalar(u8, sink.buffered(), '\n'));
    try testing.expectEqual(0, logger.dropped());
}

test "multithreaded producers emit valid JSON lines and account every drop" {
    const HammerLog = Logger(.{
        .format = .json,
        .ring = .{ .slot_size = 256, .wake = .futex },
    });

    const producers = 4;
    const per_thread = 100;
    const total = producers * per_thread;

    var out: Io.Writer.Allocating = .init(testing.allocator);
    defer out.deinit();

    var logger: HammerLog = undefined;
    try logger.init(testing.allocator, testing.io, 16, .{ .sink = &out.writer, .level = .info });
    defer logger.deinit(testing.allocator);

    const consumer: Thread = try .spawn(.{}, struct {
        fn run(l: *HammerLog) void {
            while (l.waitForData()) {
                l.drain();
            }
            l.drain();
        }
    }.run, .{&logger});

    var threads: [producers]Thread = undefined;
    for (&threads, 0..) |*t, id| {
        t.* = try Thread.spawn(.{}, struct {
            fn run(l: *HammerLog, tid: u16) void {
                setThreadId(tid);
                defer clearThreadId();
                for (0..per_thread) |seq| {
                    l.info(.hammer, "msg", .{ .seq = seq });
                }
            }
        }.run, .{ &logger, @as(u16, @intCast(id)) });
    }
    for (&threads) |*t| t.join();
    logger.requestShutdown();
    consumer.join();

    var lines: u64 = 0;
    var iter = mem.splitScalar(u8, out.written(), '\n');
    while (iter.next()) |line| {
        if (line.len == 0) continue;
        const parsed = try json.parseFromSlice(json.Value, testing.allocator, line, .{});
        defer parsed.deinit();
        try testing.expectEqualStrings("msg", parsed.value.object.get("message").?.string);
        try testing.expect(parsed.value.object.get("tid") != null);
        lines += 1;
    }

    try testing.expectEqual(logger.ring.head(), lines);
    try testing.expectEqual(total, lines + logger.dropped());
}

test "singleton re-exports thread helpers and limit" {
    const S = Singleton(.{
        .format = .json,
        .ring = .{ .slot_size = 512, .wake = .none },
    });

    var buf: [512]u8 = undefined;
    var w: Io.Writer = .fixed(&buf);
    try S.init(testing.allocator, testing.io, 8, .{ .sink = &w, .level = .info });
    defer S.deinit(testing.allocator);

    S.setThreadId(7);
    defer S.clearThreadId();
    S.setTimestamp(.fromNanoseconds(2 * time.ns_per_s));
    defer S.clearTimestamp();

    S.info("hello", .{ .name = S.limit("abcdef", 3) });
    S.drain();
    try testing.expectEqualStrings(
        "{\"time\":2000,\"level\":\"info\",\"tid\":7,\"message\":\"hello\",\"name\":\"abc\"}\n",
        w.buffered(),
    );
}

/// A buffered test sink with controllable write and flush failures. `drain`
/// copies the writer buffer and incoming data to `out`; a failed `flush`
/// leaves the buffer intact, like a file writer that keeps its buffer.
const TestSink = struct {
    out: [8192]u8 = undefined,
    out_len: usize = 0,
    buffer: [1024]u8 = undefined,
    writer: Io.Writer = undefined,
    fail_drains: usize = 0,
    fail_flush: bool = false,
    partial_drain: bool = false,

    const vtable: Io.Writer.VTable = .{
        .drain = drain,
        .flush = flush,
    };

    fn init(self: *TestSink, capacity: usize) void {
        self.out_len = 0;
        self.fail_drains = 0;
        self.fail_flush = false;
        self.partial_drain = false;
        self.writer = .{
            .vtable = &vtable,
            .buffer = self.buffer[0..capacity],
        };
    }

    fn drain(w: *Io.Writer, data: []const []const u8, splat: usize) Io.Writer.Error!usize {
        const self: *TestSink = @fieldParentPtr("writer", w);
        if (self.fail_drains > 0) {
            self.fail_drains -= 1;
            if (self.partial_drain) {
                const buffered = w.buffer[0..w.end];
                if (buffered.len > 0) {
                    const take = buffered.len / 2;
                    @memcpy(self.out[self.out_len..][0..take], buffered[0..take]);
                    self.out_len += take;
                    const rest_len = buffered.len - take;
                    @memmove(w.buffer[0..rest_len], buffered[take..]);
                    w.end = rest_len;
                } else {
                    const slice = data[0];
                    const take = slice.len / 2;
                    @memcpy(self.out[self.out_len..][0..take], slice[0..take]);
                    self.out_len += take;
                }
            }
            return error.WriteFailed;
        }
        const buffered = w.buffer[0..w.end];
        @memcpy(self.out[self.out_len..][0..buffered.len], buffered);
        self.out_len += buffered.len;
        w.end = 0;
        var consumed: usize = 0;
        for (data[0 .. data.len - 1]) |slice| {
            @memcpy(self.out[self.out_len..][0..slice.len], slice);
            self.out_len += slice.len;
            consumed += slice.len;
        }
        const pattern = data[data.len - 1];
        var repeat = splat;
        while (repeat > 0) : (repeat -= 1) {
            @memcpy(self.out[self.out_len..][0..pattern.len], pattern);
            self.out_len += pattern.len;
            consumed += pattern.len;
        }
        return consumed;
    }

    fn flush(w: *Io.Writer) Io.Writer.Error!void {
        const self: *TestSink = @fieldParentPtr("writer", w);
        if (self.fail_flush) {
            self.fail_flush = false;
            return error.WriteFailed;
        }
        return Io.Writer.defaultFlush(w);
    }

    fn written(self: *const TestSink) []const u8 {
        return self.out[0..self.out_len];
    }
};

const SyncJsonLog = Logger(.{
    .format = .json,
    .mode = .sync,
    .ring = .{ .slot_size = 512, .wake = .none },
});

const SyncLogfmtLog = Logger(.{
    .format = .logfmt,
    .mode = .sync,
    .ring = .{ .slot_size = 512, .wake = .none },
});

test "sync mode writes inline, allocates no ring, and stubs the consumer API" {
    var failing: testing.FailingAllocator = .init(testing.allocator, .{ .fail_index = 0 });
    var buf: [1024]u8 = undefined;
    var sink: Io.Writer = .fixed(&buf);
    var logger: SyncJsonLog = undefined;
    try logger.init(failing.allocator(), testing.io, 8, .{ .sink = &sink, .level = .info });
    defer logger.deinit(failing.allocator());
    try testing.expectEqual(@as(usize, 0), failing.allocations);

    setTimestamp(.fromNanoseconds(1737907200123 * time.ns_per_ms));
    defer setTimestamp(.zero);

    logger.info(.server, "listening", .{ .port = 6666 });
    const expected =
        "{\"time\":1737907200123,\"level\":\"info\",\"scope\":\"server\"," ++
        "\"message\":\"listening\",\"port\":6666}\n";
    try testing.expectEqualStrings(expected, sink.buffered());

    // The drain and consumer surface exist and do nothing.
    logger.drain();
    try testing.expectEqualStrings(expected, sink.buffered());
    try testing.expect(!logger.hasUndrained());
    try testing.expectEqual(@as(i32, -1), logger.pollFd());
    logger.armDoorbell();
    logger.disarmDoorbell();
    try testing.expect(!logger.waitForData());
    try testing.expect(!logger.isShutdown());
    logger.requestShutdown();
    try testing.expect(logger.isShutdown());
    try testing.expectEqual(@as(u64, 0), logger.dropped());
}

test "sync mode matches ring bytes and owns a borrowed one-line preview" {
    const RingLog = Logger(.{
        .format = .json,
        .ring = .{ .slot_size = 512, .wake = .none },
    });

    var ring_buf: [1024]u8 = undefined;
    var ring_sink: Io.Writer = .fixed(&ring_buf);
    var ring_logger: RingLog = undefined;
    try ring_logger.init(testing.allocator, testing.io, 8, .{
        .sink = &ring_sink,
        .level = .info,
    });
    defer ring_logger.deinit(testing.allocator);

    var sync_buf: [1024]u8 = undefined;
    var sync_sink: Io.Writer = .fixed(&sync_buf);
    var sync_logger: SyncJsonLog = undefined;
    try sync_logger.init(testing.allocator, testing.io, 8, .{
        .sink = &sync_sink,
        .level = .info,
    });
    defer sync_logger.deinit(testing.allocator);

    setTimestamp(.fromNanoseconds(1737907200123 * time.ns_per_ms));
    defer setTimestamp(.zero);

    // A multi-line binary preview borrowed from a reusable buffer.
    var preview = "line1\n\xffline2".*;
    ring_logger.info(.pump, "block", .{ .preview = &preview });
    sync_logger.info(.pump, "block", .{ .preview = &preview });
    @memset(&preview, 'Z');

    ring_logger.drain();
    const out = sync_sink.buffered();
    try testing.expectEqualStrings(ring_sink.buffered(), out);
    try testing.expectEqual(@as(usize, 1), mem.countScalar(u8, out, '\n'));
    try testing.expect(mem.find(u8, out, "line1\\n") != null);
    try testing.expect(mem.find(u8, out, "line2") != null);
    try testing.expect(mem.find(u8, out, "Z") == null);
    try testing.expectEqual(@as(u64, 0), sync_logger.dropped());
}

test "sync logfmt keeps a borrowed multi-line preview on one line" {
    var ring_buf: [1024]u8 = undefined;
    var ring_sink: Io.Writer = .fixed(&ring_buf);
    const RingLog = Logger(.{
        .format = .logfmt,
        .ring = .{ .slot_size = 512, .wake = .none },
    });
    var ring_logger: RingLog = undefined;
    try ring_logger.init(testing.allocator, testing.io, 8, .{
        .sink = &ring_sink,
        .level = .info,
    });
    defer ring_logger.deinit(testing.allocator);

    var sync_buf: [1024]u8 = undefined;
    var sync_sink: Io.Writer = .fixed(&sync_buf);
    var sync_logger: SyncLogfmtLog = undefined;
    try sync_logger.init(testing.allocator, testing.io, 8, .{
        .sink = &sync_sink,
        .level = .info,
    });
    defer sync_logger.deinit(testing.allocator);

    setTimestamp(.fromNanoseconds(1737907200123 * time.ns_per_ms));
    defer setTimestamp(.zero);

    var preview = "one\ntwo\nthree".*;
    ring_logger.info(.pump, "block", .{ .preview = &preview });
    sync_logger.info(.pump, "block", .{ .preview = &preview });
    @memset(&preview, 'Z');

    ring_logger.drain();
    const out = sync_sink.buffered();
    try testing.expectEqualStrings(ring_sink.buffered(), out);
    try testing.expectEqual(@as(usize, 1), mem.countScalar(u8, out, '\n'));
    try testing.expect(mem.find(u8, out, "one\\ntwo\\nthree") != null);
    try testing.expect(mem.find(u8, out, "Z") == null);
}

test "sync mode counts a failed sink write as dropped" {
    var sink: Io.Writer = .failing;
    var logger: SyncJsonLog = undefined;
    try logger.init(testing.allocator, testing.io, 8, .{ .sink = &sink, .level = .info });
    defer logger.deinit(testing.allocator);

    setTimestamp(.fromNanoseconds(1737907200123 * time.ns_per_ms));
    defer setTimestamp(.zero);

    logger.info(.net, "lost", .{});
    logger.warn(.net, "lost too", .{});
    try testing.expectEqual(@as(u64, 2), logger.dropped());
}

test "sync mode flushes each entry before info returns" {
    var sink: TestSink = undefined;
    sink.init(256);
    var logger: SyncJsonLog = undefined;
    try logger.init(testing.allocator, testing.io, 8, .{ .sink = &sink.writer, .level = .info });
    defer logger.deinit(testing.allocator);

    setTimestamp(.fromNanoseconds(1737907200123 * time.ns_per_ms));
    defer setTimestamp(.zero);

    logger.info(.net, "flushed", .{ .n = 1 });
    // The buffered sink must have drained before info returned.
    try testing.expectEqual(@as(usize, 0), sink.writer.end);
    const out = sink.written();
    try testing.expect(mem.find(u8, out, "\"message\":\"flushed\"") != null);
    try testing.expectEqual(@as(usize, 1), mem.countScalar(u8, out, '\n'));
    try testing.expectEqual(@as(u64, 0), logger.dropped());
}

test "sync mode counts a failed flush and buffered bytes still emerge later" {
    var sink: TestSink = undefined;
    sink.init(512);
    sink.fail_flush = true;
    var logger: SyncJsonLog = undefined;
    try logger.init(testing.allocator, testing.io, 8, .{ .sink = &sink.writer, .level = .info });
    defer logger.deinit(testing.allocator);

    setTimestamp(.fromNanoseconds(1737907200123 * time.ns_per_ms));
    defer setTimestamp(.zero);

    logger.info(.net, "first", .{});
    try testing.expectEqual(@as(u64, 1), logger.dropped());
    try testing.expectEqual(@as(usize, 0), sink.out_len);
    try testing.expect(sink.writer.end > 0);

    logger.info(.net, "second", .{});
    logger.info(.net, "third", .{});
    try testing.expectEqual(@as(u64, 1), logger.dropped());

    const out = sink.written();
    try testing.expectEqual(@as(usize, 3), mem.countScalar(u8, out, '\n'));
    var lines: usize = 0;
    var iter = mem.splitScalar(u8, out, '\n');
    while (iter.next()) |line| {
        if (line.len == 0) continue;
        const parsed = try json.parseFromSlice(json.Value, testing.allocator, line, .{});
        defer parsed.deinit();
        lines += 1;
    }
    try testing.expectEqual(@as(usize, 3), lines);
}

test "sync mode separates a partial line after a failed write" {
    var sink: TestSink = undefined;
    sink.init(0);
    sink.fail_drains = 1;
    sink.partial_drain = true;
    var logger: SyncJsonLog = undefined;
    try logger.init(testing.allocator, testing.io, 8, .{ .sink = &sink.writer, .level = .info });
    defer logger.deinit(testing.allocator);

    setTimestamp(.fromNanoseconds(1737907200123 * time.ns_per_ms));
    defer setTimestamp(.zero);

    logger.info(.net, "first", .{});
    logger.info(.net, "second", .{});
    logger.info(.net, "third", .{});
    try testing.expectEqual(@as(u64, 1), logger.dropped());

    const out = sink.written();
    try testing.expectEqual(@as(usize, 3), mem.countScalar(u8, out, '\n'));
    var valid: usize = 0;
    var iter = mem.splitScalar(u8, out, '\n');
    while (iter.next()) |line| {
        if (line.len == 0) continue;
        const parsed = json.parseFromSlice(json.Value, testing.allocator, line, .{}) catch continue;
        defer parsed.deinit();
        const message = parsed.value.object.get("message").?.string;
        if (valid == 0) {
            try testing.expectEqualStrings("second", message);
        } else {
            try testing.expectEqualStrings("third", message);
        }
        valid += 1;
    }
    try testing.expectEqual(@as(usize, 2), valid);
}

test "sync mode emits a truncation marker instead of dropping an overlong entry" {
    var buf: [512]u8 = undefined;
    var sink: Io.Writer = .fixed(&buf);
    var logger: SyncJsonLog = undefined;
    try logger.init(testing.allocator, testing.io, 8, .{ .sink = &sink, .level = .info });
    defer logger.deinit(testing.allocator);

    setTimestamp(.fromNanoseconds(1737907200123 * time.ns_per_ms));
    defer setTimestamp(.zero);

    var long: [620]u8 = @splat('x');
    logger.info(null, "big", .{ .blob = &long });
    const out = sink.buffered();
    try testing.expect(mem.find(u8, out, "log entry truncated") != null);
    try testing.expectEqual(@as(usize, 1), mem.countScalar(u8, out, '\n'));
    try testing.expectEqual(@as(u64, 0), logger.dropped());
}

test "sync mode multi-producer writes whole JSON lines under the lock" {
    const SyncHammerLog = Logger(.{
        .format = .json,
        .mode = .sync,
        .ring = .{ .slot_size = 256, .wake = .none },
    });

    const producers = 4;
    const per_thread = 100;
    const total = producers * per_thread;

    var out: Io.Writer.Allocating = .init(testing.allocator);
    defer out.deinit();

    var logger: SyncHammerLog = undefined;
    try logger.init(testing.allocator, testing.io, 8, .{ .sink = &out.writer, .level = .info });
    defer logger.deinit(testing.allocator);

    var threads: [producers]Thread = undefined;
    for (&threads, 0..) |*t, id| {
        t.* = try Thread.spawn(.{}, struct {
            fn run(l: *SyncHammerLog, tid: u16) void {
                setThreadId(tid);
                defer clearThreadId();
                for (0..per_thread) |seq| {
                    l.info(.hammer, "msg", .{ .seq = seq });
                }
            }
        }.run, .{ &logger, @as(u16, @intCast(id)) });
    }
    for (&threads) |*t| t.join();

    var lines: usize = 0;
    var iter = mem.splitScalar(u8, out.written(), '\n');
    while (iter.next()) |line| {
        if (line.len == 0) continue;
        const parsed = try json.parseFromSlice(json.Value, testing.allocator, line, .{});
        defer parsed.deinit();
        try testing.expectEqualStrings("msg", parsed.value.object.get("message").?.string);
        try testing.expect(parsed.value.object.get("tid") != null);
        lines += 1;
    }
    try testing.expectEqual(total, lines);
    try testing.expectEqual(@as(u64, 0), logger.dropped());
}

test "sync singleton writes without a drain and routes std.log through the hook" {
    const SyncSingleton = Singleton(.{
        .format = .json,
        .mode = .sync,
        .ring = .{ .slot_size = 512, .wake = .none },
    });

    var buf: [1024]u8 = undefined;
    var w: Io.Writer = .fixed(&buf);
    try SyncSingleton.init(testing.allocator, testing.io, 8, .{ .sink = &w, .level = .info });
    defer SyncSingleton.deinit(testing.allocator);

    setTimestamp(.fromNanoseconds(1737907200123 * time.ns_per_ms));
    defer setTimestamp(.zero);

    SyncSingleton.info("ready", .{ .port = 8080 });
    SyncSingleton.scoped(.net).warn("closed", .{ .len = 3 });
    SyncSingleton.stdLogFn(.err, .tls, "bad cert: {d}", .{7});
    SyncSingleton.drain();

    const out = w.buffered();
    try testing.expect(mem.find(u8, out, "\"message\":\"ready\"") != null);
    try testing.expect(mem.find(u8, out, "\"scope\":\"net\"") != null);
    try testing.expect(mem.find(u8, out, "\"message\":\"bad cert: 7\"") != null);
    try testing.expectEqual(@as(usize, 3), mem.countScalar(u8, out, '\n'));
    try testing.expectEqual(@as(u64, 0), SyncSingleton.dropped());
}

test {
    testing.refAllDecls(@This());
}
