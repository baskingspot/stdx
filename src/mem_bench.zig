//! The mem module's benchmarks: the SIMD last-non-zero scan against a scalar
//! reverse loop, and the word scans against the plain member scan they
//! replace.

const testingx = @import("testingx");

const std = @import("std");
const stdx = @import("stdx");
const memx = stdx.mem;
const shell = stdx.shell;

const buffer_len = 4096;

fn scalarLastNonZero(buf: []const u8) ?usize {
    var i = buf.len;
    while (i > 0) {
        i -= 1;
        if (buf[i] != 0) return i;
    }
    return null;
}

pub fn benchmarkLastIndexOfNonZero(b: *testingx.B) !void {
    var buffer: [buffer_len]u8 = @splat(0);
    buffer[0] = 1;

    var sink: usize = 0;
    defer b.keepAlive(sink);
    while (try b.loop()) {
        const hidden = b.blackBox(&buffer);
        sink +%= memx.lastIndexOfNonZero(hidden).?;
    }
}

pub fn benchmarkScalarLastNonZero(b: *testingx.B) !void {
    var buffer: [buffer_len]u8 = @splat(0);
    buffer[0] = 1;

    var sink: usize = 0;
    defer b.keepAlive(sink);
    while (try b.loop()) {
        const hidden = b.blackBox(&buffer);
        sink +%= scalarLastNonZero(hidden).?;
    }
}

/// A 4 KB shell script body: filler the scanners read past, then one whole
/// `source` near the end. `std.mem.indexOf` and `findWord` agree on this
/// buffer, so the two rows differ by the boundary check alone.
const script = blk: {
    @setEvalBranchQuota(20000);
    var out: [buffer_len]u8 = undefined;
    const filler = "use nixpkgs\n";
    var i: usize = 0;
    while (i < out.len) : (i += 1) out[i] = filler[i % filler.len];
    const tail = "source local.env\n";
    @memcpy(out[out.len - tail.len ..], tail);
    break :blk out;
};

/// The same length, with `source` only ever a prefix of `source_env`. The
/// boundary rule rejects every occurrence, so the walk reaches the end.
const script_with_prefixes = blk: {
    @setEvalBranchQuota(20000);
    var out: [buffer_len]u8 = undefined;
    const filler = "source_env other.env\n";
    var i: usize = 0;
    while (i < out.len) : (i += 1) out[i] = filler[i % filler.len];
    break :blk out;
};

pub fn benchmarkFindWord(b: *testingx.B) !void {
    var sink: usize = 0;
    defer b.keepAlive(sink);
    while (try b.loop()) {
        const hidden = b.blackBox(&script);
        sink +%= memx.findWord(hidden, "source", shell.isNameByte).?;
    }
}

/// The baseline: the plain member scan over the same buffer, which returns
/// the same index.
pub fn benchmarkPlainFind(b: *testingx.B) !void {
    var sink: usize = 0;
    defer b.keepAlive(sink);
    while (try b.loop()) {
        const hidden = b.blackBox(&script);
        sink +%= std.mem.find(u8, hidden, "source").?;
    }
}

/// Every occurrence is a prefix of a longer name, so the result is null and
/// the cost is one rejected match per line.
pub fn benchmarkFindWordRejected(b: *testingx.B) !void {
    var sink: usize = 0;
    defer b.keepAlive(sink);
    while (try b.loop()) {
        const hidden = b.blackBox(&script_with_prefixes);
        sink +%= memx.findWord(hidden, "source", shell.isNameByte) orelse 0;
    }
}

/// The tokenizer over the same body, counting the names it yields.
pub fn benchmarkTokenizeWords(b: *testingx.B) !void {
    var sink: usize = 0;
    defer b.keepAlive(sink);
    while (try b.loop()) {
        const hidden = b.blackBox(&script_with_prefixes);
        var words = memx.tokenizeWords(shell.isNameByte, hidden);
        while (words.next()) |word| sink +%= word.len;
    }
}
