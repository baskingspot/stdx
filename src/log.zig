//! Structured logging: a level, a comptime scope tag, a message, and a
//! tuple of key/value fields, serialized as JSON or as logfmt.
//!
//! Two layers. `Logger(options)` is the value type: the caller owns an
//! instance, owns its ring, and drains it from the loop it already runs.
//! `singleton(options)` puts the same type behind a namespace with one
//! global instance and free functions, so a call site reads
//! `log.info(.server, "listening", .{ .addr = addr })` like `std.log`,
//! and `singleton.stdLogFn` installs as `std_options.logFn` to route
//! std's own logging through the same sink.
//!
//! A producer never blocks. It claims a slot of a `slot_ring.Mpsc`,
//! serializes the entry into it, and commits. A full ring refuses the
//! entry and counts it (`dropped`); the consumer drains in order and
//! stops at the first uncommitted claim. The policy is `.drop_new`, so
//! the loss is the newest entries and every refusal is accounted.
//!
//! Timestamps come from the caller. A thread calls `setTimestamp` once
//! per tick with its own cached sample, and the entries it emits carry
//! that sample. A thread that never set one reads `.real` directly, so
//! an unset timestamp is correct, only slower. No clock call happens on
//! the warm path, and a worker's entry carries the same sample its loop
//! acted on.
//!
//! The `std.log` hook maps std's four levels onto `error`, `warn`,
//! `info`, and `debug`, keeps the scope tag, and renders the format
//! string into the entry's message. Key/value fields come only from the
//! direct API: a format string has no field names. Before the singleton
//! installs, the hook forwards to `std.log.defaultLog`.
//!
//! Linux only, because the transport is.

const std = @import("std");
const assert = std.debug.assert;
const Io = std.Io;
const testing = std.testing;
const atomic = std.atomic;
const mem = std.mem;
const json = std.json;
const time = std.time;
const unicode = std.unicode;
const linux = std.os.linux;

const slot_ring = @import("slot_ring.zig");
const timex = @import("time.zig");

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

/// Comptime configuration. The format picks a serializer at compile
/// time; the ring fields are `slot_ring.Mpsc`'s own.
// ast-grep-ignore: public-struct-field-default -- comptime config: call sites override one knob
pub const Options = struct {
    format: Format = .json,
    ring: slot_ring.Options = .{ .wake = .eventfd },
};

/// Runtime configuration for `init`, and for `singleton.init`.
pub const Config = struct {
    /// Where the consumer writes drained entries. The writer is borrowed
    /// and must outlive every drain.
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
/// per tick. Zero means never set: the read falls back to `.real`.
threadlocal var thread_timestamp: Io.Timestamp = .zero;

/// Store the calling thread's timestamp. A loop calls this once per
/// iteration with the sample it already took, and every entry the thread
/// emits carries that sample.
pub fn setTimestamp(ts: Io.Timestamp) void {
    thread_timestamp = ts;
}

inline fn timestamp() Io.Timestamp {
    if (thread_timestamp.nanoseconds != 0) return thread_timestamp;
    return timex.now(.real);
}

/// A logging instance: one MPSC ring, a runtime level, and a sink.
///
/// The caller initializes it before any thread that logs and drains it
/// from the loop that owns the sink. `deinit` requires no producers or
/// consumer left, the same contract as the ring's.
pub fn Logger(comptime options: Options) type {
    comptime {
        if (options.ring.on_full != .drop_new) {
            @compileError("log.Logger: the drain owns its read position, " ++
                "so on_full must be .drop_new");
        }
    }

    return struct {
        const Self = @This();

        /// The ring type, exposed so a caller can size buffers from
        /// `payload_size`.
        pub const Ring = slot_ring.Mpsc(options.ring);
        pub const payload_size = Ring.payload_size;

        ring: Ring,
        level: atomic.Value(Level),
        sink: *Io.Writer,
        /// Process start, for logfmt's relative timestamps.
        start: Io.Timestamp,
        /// The consumer's read position, owned here and advanced only
        /// past a committed entry that was released.
        read_head: u64,
        dropped_count: atomic.Value(u64),

        /// Initialize the ring and bind the sink. `num_slots` rounds up
        /// to a power of two. `io` is the futex backend for that flavor
        /// and ignored by the others.
        pub fn init(
            self: *Self,
            gpa: mem.Allocator,
            io: Io,
            num_slots: usize,
            config: Config,
        ) !void {
            try self.ring.init(gpa, io, num_slots);
            self.level = .init(config.level);
            self.sink = config.sink;
            // A real read, once: json wants wall time, and logfmt wants
            // a start to subtract from, so both need the true clock here
            // whatever the thread sample says.
            self.start = timex.now(.real);
            self.read_head = 0;
            self.dropped_count = .init(0);
        }

        /// Free the ring. Requires no producers, consumer, or leases.
        pub fn deinit(self: *Self, gpa: mem.Allocator) void {
            self.ring.deinit(gpa);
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
            if (@backingInt(level) > @backingInt(self.level.load(.monotonic))) return;

            const ts = timestamp();

            var lease = self.ring.acquire() orelse {
                // A full ring of undrained entries: this one drops, and
                // the count closes the total with `head`.
                _ = self.dropped_count.fetchAdd(1, .monotonic);
                if (comptime level == .panic) @panic(msg);
                return;
            };
            var w = lease.writer();
            self.serializeEntry(scope, level, msg, ts, args, &w) catch {
                // The entry outgrew its slot: emit a marker instead of
                // dropping it silently. The marker is tiny, so it fits.
                w = lease.writer();
                self.serializeEntry(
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

            if (comptime level == .panic) @panic(msg);
        }

        fn serializeEntry(
            self: *const Self,
            comptime scope: ?@EnumLiteral(),
            comptime level: Level,
            msg: []const u8,
            ts: Io.Timestamp,
            args: anytype,
            w: *Io.Writer,
        ) Io.Writer.Error!void {
            return switch (options.format) {
                .json => serializeJson(scope, level, msg, ts, args, w),
                .logfmt => serializeLogfmt(self.start, scope, level, msg, ts, args, w),
            };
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
            self.serializeEntry(
                null,
                level,
                msg,
                timestamp(),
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

        /// Entries refused by a full ring, one per refusal. Every entry
        /// is delivered or refused, so this closes the total with
        /// `ring.head()`.
        pub fn dropped(self: *const Self) u64 {
            return self.dropped_count.load(.monotonic);
        }

        /// A committed entry sits at the read position: the condition
        /// that skips the wait after arming the doorbell.
        pub fn hasUndrained(self: *const Self) bool {
            return self.ring.read(self.read_head) != null;
        }

        /// The fd to poll alongside the loop's other descriptors.
        /// `.eventfd` only.
        pub fn pollFd(self: *const Self) i32 {
            comptime assert(options.ring.wake == .eventfd);
            return self.ring.pollFd();
        }

        /// Arm the doorbell for the wait about to happen, and disarm on
        /// every wake. `.eventfd` only.
        pub fn armDoorbell(self: *Self) void {
            comptime assert(options.ring.wake == .eventfd);
            self.ring.armDoorbell();
        }

        /// Disarm the doorbell: a consumer that stays armed pays a poke
        /// per commit. `.eventfd` only.
        pub fn disarmDoorbell(self: *Self) void {
            comptime assert(options.ring.wake == .eventfd);
            self.ring.disarmDoorbell();
        }
    };
}

/// A global instance with free functions, the `std.log` shape. One
/// instantiation per distinct `options`, so two call sites that ask for
/// the same configuration share one instance.
///
/// Install before any thread that logs, and tear down only after they
/// join. Calls before `init` and after `deinit` forward to
/// `std.log.defaultLog`, so a program that never installs gets std's own
/// output instead of silence.
pub fn Singleton(comptime options: Options) type {
    return struct {
        const Log = Logger(options);

        var instance: Log = undefined;
        var up: atomic.Value(bool) = .init(false);

        /// Initialize the global instance. Installing after a thread
        /// starts is the caller's bug, not a supported state.
        pub fn init(gpa: mem.Allocator, io: Io, num_slots: usize, config: Config) !void {
            try instance.init(gpa, io, num_slots, config);
            up.store(true, .release);
        }

        /// Tear the global instance down. Later calls forward to
        /// `std.log.defaultLog` until the next install.
        pub fn deinit(gpa: mem.Allocator) void {
            up.store(false, .release);
            instance.deinit(gpa);
        }

        fn installed() bool {
            return up.load(.acquire);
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
            if (!installed()) {
                fallback(level, scope, msg);
                if (comptime level == .panic) @panic(msg);
                return;
            }
            instance.emit(scope, level, msg, args);
        }

        /// Before install, and after teardown: std's own output, with
        /// the message only. The fields belong to the structured path,
        /// and std.log takes a format string, not a tuple.
        fn fallback(comptime level: Level, comptime scope: ?@EnumLiteral(), msg: []const u8) void {
            const mapped: std.log.Level = switch (level) {
                .panic, .@"error" => .err,
                .warn => .warn,
                .info => .info,
                .debug, .trace => .debug,
            };
            if (comptime !std.log.logEnabled(mapped, scope orelse .default)) return;
            std.log.defaultLog(mapped, scope orelse .default, "{s}", .{msg});
        }

        /// The `std.log` hook. Install it as
        /// `pub const std_options: std.Options = .{ .logFn = log.stdLogFn };`
        ///
        /// std's levels map to `error`, `warn`, `info`, and `debug`; the
        /// scope tag passes through, so `std.log.scoped(.foo)` keeps its
        /// tag; the format string renders into the entry's message,
        /// truncated with an ellipsis if it does not fit. Before install
        /// it forwards to `std.log.defaultLog`, which is exactly what
        /// would have run without the hook.
        pub fn stdLogFn(
            comptime level: std.log.Level,
            comptime scope: @EnumLiteral(),
            comptime fmt: []const u8,
            args: anytype,
        ) void {
            if (!installed()) return std.log.defaultLog(level, scope, fmt, args);

            const mapped: Level = switch (level) {
                .err => .@"error",
                .warn => .warn,
                .info => .info,
                .debug => .debug,
            };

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

        /// Drain the global instance; a no-op before install.
        pub fn drain() void {
            if (installed()) instance.drain();
        }

        pub fn setLevel(level: Level) void {
            if (installed()) instance.setLevel(level);
        }

        pub fn getLevel() Level {
            return if (installed()) instance.getLevel() else .info;
        }

        pub fn dropped() u64 {
            return if (installed()) instance.dropped() else 0;
        }

        pub fn hasUndrained() bool {
            return if (installed()) instance.hasUndrained() else false;
        }

        pub fn pollFd() i32 {
            if (!installed()) return -1;
            return instance.pollFd();
        }

        pub fn armDoorbell() void {
            if (installed()) instance.armDoorbell();
        }

        pub fn disarmDoorbell() void {
            if (installed()) instance.disarmDoorbell();
        }

        /// The watchdog's path: one line, formatted into the caller's
        /// buffer, never queued. Requires the instance: it needs the
        /// start time that `init` recorded.
        pub fn formatLine(
            comptime level: Level,
            msg: []const u8,
            args: anytype,
            buf: []u8,
        ) []const u8 {
            assert(installed());
            return instance.formatLine(level, msg, args, buf);
        }

        /// The calling thread's cached timestamp, the same value the
        /// instance methods read.
        pub fn setTimestamp(ts: Io.Timestamp) void {
            thread_timestamp = ts;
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
            self.logger.trace(scope, msg, args);
        }
    };
}

// Serialization: JSON and logfmt, chosen at compile time by `Options`.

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
    var jw: json.Stringify = .{ .writer = w, .options = .{} };
    try jw.beginObject();
    try jw.objectField("time");
    try jw.write(ts.toMilliseconds());
    try jw.objectField("level");
    try jw.write(@tagName(level));
    if (scope) |s| {
        try jw.objectField("scope");
        try jw.write(@tagName(s));
    }
    if (thread_id) |tid| {
        try jw.objectField("tid");
        try jw.write(tid);
    }
    try jw.objectField("message");
    try writeJsonString(&jw, msg);

    const args_info = @typeInfo(@TypeOf(args)).@"struct";
    inline for (args_info.field_names) |field_name| {
        try jw.objectField(field_name);
        try writeJsonValue(&jw, @field(args, field_name));
    }

    try jw.endObject();
}

/// Write a value in JSON form. Types with a format method render
/// JSON-safe text (addresses, codes), so they are quoted like strings.
fn writeJsonValue(jw: *json.Stringify, value: anytype) json.Stringify.Error!void {
    const T = @TypeOf(value);
    const type_info = @typeInfo(T);
    if (type_info == .optional) {
        if (value) |v| {
            try writeJsonValue(jw, v);
        } else {
            try jw.write(null);
        }
    } else if (comptime hasFormatMethod(T)) {
        try jw.print("\"{f}\"", .{value});
    } else if (type_info == .@"union" and type_info.@"union".tag_type != null) {
        try jw.write(@tagName(value));
    } else if (type_info == .@"enum") {
        var buffer: [64]u8 = undefined;
        var w: Io.Writer = .fixed(&buffer);
        try writeEnumTag(&w, value);
        try writeJsonString(jw, w.buffered());
    } else if (type_info == .pointer and !comptime isStringLike(T)) {
        try jw.print("\"0x{x}\"", .{@intFromPtr(value)});
    } else if (type_info == .pointer and comptime isStringLike(T)) {
        try writeJsonString(jw, value);
    } else {
        try jw.write(value);
    }
}

/// Write `bytes` as one JSON string. Valid UTF-8 takes std's fast path;
/// anything else is escaped with U+FFFD in place of each bad sequence,
/// because `std.json` encodes an invalid byte slice as an integer array,
/// and a log field must stay a string.
fn writeJsonString(jw: *json.Stringify, bytes: []const u8) json.Stringify.Error!void {
    if (unicode.utf8ValidateSlice(bytes)) return jw.write(bytes);

    try jw.beginWriteRaw();
    defer jw.endWriteRaw();
    const w = jw.writer;
    try w.writeByte('"');
    var i: usize = 0;
    while (i < bytes.len) {
        const b = bytes[i];
        const seq_len = unicode.utf8ByteSequenceLength(b) catch {
            try w.writeAll("\\uFFFD");
            i += 1;
            continue;
        };
        if (i + seq_len > bytes.len or !unicode.utf8ValidateSlice(bytes[i .. i + seq_len])) {
            try w.writeAll("\\uFFFD");
            i += 1;
            continue;
        }
        if (seq_len == 1) {
            switch (b) {
                '"' => try w.writeAll("\\\""),
                '\\' => try w.writeAll("\\\\"),
                '\n' => try w.writeAll("\\n"),
                '\r' => try w.writeAll("\\r"),
                '\t' => try w.writeAll("\\t"),
                0x00...0x08, 0x0b, 0x0c, 0x0e...0x1f => try w.print("\\u{x:0>4}", .{b}),
                else => try w.writeByte(b),
            }
        } else {
            try w.writeAll(bytes[i .. i + seq_len]);
        }
        i += seq_len;
    }
    try w.writeByte('"');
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
    comptime assert(@typeInfo(@TypeOf(value)) == .@"enum");
    inline for (@typeInfo(@TypeOf(value)).@"enum".fields) |field| {
        if (field.value == @backingInt(value)) return w.writeAll(field.name);
    }
    try w.print("{d}", .{@backingInt(value)});
}

// ANSI color codes for the logfmt dev format.
const ansi = struct {
    const reset = "\x1b[0m";
    const bold = "\x1b[1m";
    const dim = "\x1b[2m";
    const red = "\x1b[31m";
    const bold_red = "\x1b[1;31m";
    const green = "\x1b[32m";
    const yellow = "\x1b[33m";
    const cyan = "\x1b[36m";
    const magenta = "\x1b[35m";

    fn levelColor(comptime level: Level) []const u8 {
        return switch (level) {
            .panic => bold_red,
            .@"error" => red,
            .warn => yellow,
            .info => green,
            .debug => cyan,
            .trace => magenta,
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
    try w.writeAll(comptime ansi.levelColor(level) ++ level.abbrev() ++ ansi.reset);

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
            if (@hasDecl(T, "format")) {
                try value.format(w);
            } else if (@typeInfo(T) == .@"union" and @typeInfo(T).@"union".tag_type != null) {
                try w.writeAll(@tagName(value));
            } else {
                try w.print("{any}", .{value});
            }
        },
        .pointer => |ptr| {
            if (ptr.size == .slice and ptr.child == u8) {
                try w.writeByte('"');
                try w.writeAll(value);
                try w.writeByte('"');
            } else if (ptr.size == .one and @typeInfo(ptr.child) == .array) {
                try w.writeByte('"');
                try w.writeAll(value);
                try w.writeByte('"');
            } else {
                try w.print("0x{x}", .{@intFromPtr(value)});
            }
        },
        .array => |arr| {
            if (arr.child == u8) {
                try w.writeByte('"');
                try w.writeAll(&value);
                try w.writeByte('"');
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
    var addr_jw: json.Stringify = .{ .writer = &addr_w, .options = .{} };
    const addr: Addr = .{ .port = 5432 };
    try writeJsonValue(&addr_jw, addr);
    try testing.expectEqualStrings("\"127.0.0.1:5432\"", addr_w.buffered());

    // Optional values serialize as their payload or null.
    var opt_buf: [16]u8 = undefined;
    var opt_w: Io.Writer = .fixed(&opt_buf);
    var opt_jw: json.Stringify = .{ .writer = &opt_w, .options = .{} };
    const maybe: ?u8 = null;
    try writeJsonValue(&opt_jw, maybe);
    try testing.expectEqualStrings("null", opt_w.buffered());
}

test "formatLine renders one line without the ring" {
    var buf: [128]u8 = undefined;
    var sink: Io.Writer = .fixed(&buf);
    var logger = try testLogger(&sink, .info);
    defer logger.deinit(testing.allocator);

    var line_buf: [128]u8 = undefined;
    const line = logger.formatLine(.warn, "closing", .{ .reason = "deadline" }, &line_buf);
    try testing.expect(mem.endsWith(u8, line, "\n"));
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
    try testing.expect(mem.endsWith(u8, out, "...\"}\n"));
    try testing.expect(out.len < 800);
}

test {
    testing.refAllDecls(@This());
}
