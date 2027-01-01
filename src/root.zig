//! Extensions to the Zig 0.17 standard library: fixed-capacity containers,
//! strict parsers, IPv4 types, and the primitives std lacks.
//!
//! A module that extends a std namespace takes its name (`mem`, `fmt`, `net`,
//! `posix`, `heap`, `hash`). A concept std lacks gets its own (`bloom`,
//! `once`, `swiss`, `set`). A container family follows `std.array_hash_map`: the
//! module names the concept, and the constructors inside are `Custom`, `Auto`,
//! and `String`.
//!
//! The guide at <https://baskingspot.dev/stdx/> says which module to use for a
//! task, with examples. These pages are the reference for each symbol.

const std = @import("std");
const testing = std.testing;
const builtin = @import("builtin");

pub const base32 = @import("base32.zig");
pub const base64 = @import("base64.zig");
pub const bech32 = @import("bech32.zig");
pub const bit_set = @import("bit_set.zig");
pub const bloom = @import("bloom.zig");
pub const bounded_array_hash_map = @import("bounded_array_hash_map.zig");
pub const BoundedWriter = @import("BoundedWriter.zig");
pub const btree = @import("btree.zig");
pub const buffer = @import("buffer.zig");
pub const count_min = @import("count_min.zig");
pub const csv = @import("csv.zig");
pub const ct = @import("ct.zig");
pub const cuckoo = @import("cuckoo.zig");
pub const dotenv = @import("dotenv.zig");
pub const enums = @import("enums.zig");
pub const fmt = @import("fmt.zig");
pub const hash = @import("hash.zig");
pub const heap = @import("heap.zig");
pub const intern = @import("intern.zig");
pub const json = @import("json.zig");
pub const jsonc = @import("jsonc.zig");
pub const logfmt = @import("logfmt.zig");
pub const lru = @import("lru.zig");
pub const mem = @import("mem.zig");
pub const memchr = @import("memchr.zig");
pub const memmem = @import("memmem.zig");
pub const multi_array = @import("multi_array.zig");
pub const net = @import("net.zig");
pub const once = @import("once.zig");
pub const posix = @import("posix.zig");
pub const prefix_map = @import("prefix_map.zig");
pub const priority_queue = @import("priority_queue.zig");
pub const random = @import("random.zig");
pub const sentinel = @import("sentinel.zig");
pub const set = @import("set.zig");
pub const shell = @import("shell.zig");
pub const slot = @import("slot.zig");
pub const sort = @import("sort.zig");
pub const static_map = @import("static_map.zig");
pub const stdio = @import("stdio.zig");
pub const swiss = @import("swiss.zig");
pub const sync = @import("sync.zig");
pub const term = @import("term.zig");
pub const time = @import("time.zig");
pub const timers = @import("timers.zig");
pub const ultraloglog = @import("ultraloglog.zig");
pub const utf8 = @import("utf8.zig");
pub const Uuid = @import("Uuid.zig");
pub const wire = @import("wire.zig");

// The platform-pruned modules: imported here, exported below.
const fswatch_mod = @import("fswatch.zig");
const log_mod = @import("log.zig");
const pages_mod = @import("pages.zig");
const slot_ring_mod = @import("slot_ring.zig");
 
/// Recursive change hints on Linux and macOS.
pub const fswatch = switch (builtin.os.tag) {
    .linux, .macos => fswatch_mod,
    else => void,
};

/// Linux-only by design; the comptime branch prunes the import on other
/// platforms so the package builds on darwin.
pub const pages = if (builtin.os.tag == .linux) pages_mod else void;

/// Linux-only by design; the comptime branch prunes the import on other
/// platforms so the package builds on darwin.
pub const slot_ring = if (builtin.os.tag == .linux) slot_ring_mod else void;

/// Linux-only, because the transport is: the module is pruned on other
/// platforms, like `slot_ring`.
pub const log = if (builtin.os.tag == .linux) log_mod else void;
test {
    testing.refAllDecls(@This());
}
