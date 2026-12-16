//! CRC-32C, the Castagnoli checksum: `hash` for one buffer, and `append` to
//! continue a digest that is already stored.
//!
//! Castagnoli's polynomial is not IEEE 802.3's, the one `std.hash.Crc32`
//! computes. The reflected forms are 0x82F63B78 against 0xEDB88320, and the
//! check value of `"123456789"` separates them: `0xE306_9283` here,
//! `0xCBF4_3926` there. Castagnoli is the one the hardware implements, since
//! SSE4.2's `crc32` and ARMv8's `crc32c` are one instruction per eight bytes,
//! so the formats that checksum in bulk store it: iSCSI (RFC 3720), ext4,
//! btrfs, and the LevelDB family.
//!
//! `append` takes a finalized digest and returns one. A stored checksum seeds
//! the next fragment, and a chain of `append` calls equals one `hash` over the
//! concatenation. `0` starts a chain, and `append(digest, "")` is `digest`, so
//! a writer that appends empty fragments stays correct. No type holds state:
//! the digest is the whole of it, which is what a persisted field stores.
//!
//! `std.hash.crc.@"CRC-32/ISCSI"` is the same checksum with the opposite
//! convention. Its `crc` field holds the finalized digest in the SSE4.2
//! kernel and the raw running state in the generic one, so a stored value
//! means different things on different targets: a digest that continues a
//! chain through one kernel does not through the other. Nothing but a digest
//! crosses this module's API, so `append(hash(a), b)` is `hash(a ++ b)`
//! everywhere.
//!
//! The kernel is chosen through arch: a baseline x86-64 or aarch64 build
//! picks SSE4.2 or the ARMv8 CRC instructions at run time, when the host has
//! them, and falls back to slice-by-16 tables otherwise. A native or named
//! CPU build compiles the kernel directly. Both instruction kernels run three
//! independent chains, one per cycle of the instruction's latency, and combine
//! them with a table operator.

const std = @import("std");
const testing = std.testing;

const impl = @import("crc32c_impl");

/// The CRC-32C digest of `bytes`.
pub fn hash(bytes: []const u8) u32 {
    return append(0, bytes);
}

/// The CRC-32C digest of `bytes`, continued from the digest `previous`.
///
/// `previous` is `0` for the first fragment of a message. `append(digest,
/// "")` returns `digest` unchanged, so an empty fragment costs nothing and
/// changes nothing.
pub fn append(previous: u32, bytes: []const u8) u32 {
    return impl.crc32cAppend(previous, bytes.ptr, bytes.len);
}

test "hash and append cross the dispatch boundary" {
    try testing.expectEqual(@as(u32, 0xE306_9283), hash("123456789"));
    try testing.expectEqual(@as(u32, 0), hash(""));
    try testing.expectEqual(hash("123456789"), append(hash("1234"), "56789"));
    try testing.expectEqual(hash("123456789"), append(hash("123456789"), ""));
}
