//! Hash extensions to `std.hash`.
//!
//! `RapidHash` is a port of rapidhash V3: a 64-bit non-cryptographic hash
//! that takes an explicit seed, like `std.hash.Wyhash.hash`. Its output
//! reproduces upstream's reference values on every host. Upstream and
//! license are in `THIRD_PARTY.md`.
//!
//! `crc32c` is CRC-32C (Castagnoli), where the digest itself is the state:
//! `hash` for one buffer, and `append(digest, more)` to continue from a
//! stored one. The polynomial is not `std.hash.Crc32`'s IEEE one, and
//! `std.hash.crc.@"CRC-32/ISCSI"`'s `crc` field is a digest only on some
//! targets. A baseline x86-64 or aarch64 build picks SSE4.2 or ARMv8's
//! `crc32c` at run time through arch and falls back to slice-by-16 tables;
//! other targets use the tables.

const std = @import("std");
const testing = std.testing;

pub const crc32c = @import("hash/crc32c.zig");
pub const RapidHash = @import("hash/rapidhash.zig");

test {
    testing.refAllDecls(@This());
}
