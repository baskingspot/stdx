//! Check that `ct.valueBarrier` keeps a select bitwise.
//!
//! Build the probe for one target, then pass the target name and the emitted
//! assembly:
//!
//!     check-barrier aarch64 zig-out/asm/aarch64-linux-gnu.s
//!
//! The plain and barriered probes compute the same select. Their instruction
//! lines must differ, because the barrier stops the backend from folding the
//! comparison and the select into one conditional move. The barriered body
//! must also hold no conditional branch. A size comparison would pass both
//! bodies: the two can be the same length and still do different things.

const std = @import("std");
const Io = std.Io;
const print = std.debug.print;

const Range = struct { start: usize, end: usize };

pub fn main(init: std.process.Init) !void {
    const args = try init.minimal.args.toSlice(init.arena.allocator());
    if (args.len != 3) {
        print("usage: check-barrier <aarch64|x86_64> <assembly.s>\n", .{});
        std.process.exit(2);
    }
    const target = args[1];
    const path = args[2];
    if (!std.mem.eql(u8, target, "aarch64") and !std.mem.eql(u8, target, "x86_64")) {
        fail("unknown target '{s}'", .{target});
    }

    const source = Io.Dir.cwd().readFileAlloc(
        init.io,
        path,
        init.gpa,
        .limited(16 << 20),
    ) catch |err| {
        fail("read {s}: {t}", .{ path, err });
    };
    defer init.gpa.free(source);

    const plain = findBody(source, "ct_plain") orelse
        fail("no ct_plain in {s}", .{path});
    const barriered = findBody(source, "ct_barriered") orelse
        fail("no ct_barriered in {s}", .{path});

    const plain_hash = hashBody(source, plain);
    const barriered_hash = hashBody(source, barriered);
    if (plain_hash == barriered_hash) {
        fail(
            "{s}: the barrier changed nothing; the backend still recognizes the select",
            .{target},
        );
    }

    var lines = std.mem.splitScalar(u8, source[barriered.start..barriered.end], '\n');
    var past_barrier = false;
    while (lines.next()) |line| {
        const trimmed = std.mem.trim(u8, line, " \t\r");
        if (std.mem.eql(u8, trimmed, "#APP") or std.mem.eql(u8, trimmed, "//APP")) {
            past_barrier = true;
        }
        const instruction = instructionLine(line) orelse continue;
        const mnemonic = firstWord(instruction);
        if (isConditionalBranch(target, mnemonic)) {
            fail(
                "{s}: ct_barriered emits a conditional branch: {s}",
                .{ target, instruction },
            );
        }
        if (past_barrier and isConditionalMove(target, mnemonic)) {
            fail(
                "{s}: the select after the barrier is a conditional move: {s}",
                .{ target, instruction },
            );
        }
    }

    print(
        "PASS {s}: the barrier keeps the select bitwise, with no conditional branch\n",
        .{target},
    );
}

fn findBody(source: []const u8, name: []const u8) ?Range {
    var start: ?usize = null;
    var offset: usize = 0;
    var lines = std.mem.splitScalar(u8, source, '\n');
    while (lines.next()) |line| {
        if (start == null) {
            if (isLabel(std.mem.trim(u8, line, " \t\r"), name)) {
                start = offset + line.len + 1;
            }
        } else if (std.mem.startsWith(u8, line, ".Lfunc_end") or
            std.mem.startsWith(u8, line, "\t.size"))
        {
            return .{ .start = start.?, .end = offset };
        }
        offset += line.len + 1;
    }
    return null;
}

fn isLabel(line: []const u8, name: []const u8) bool {
    if (!std.mem.endsWith(u8, line, ":")) return false;
    const label = line[0 .. line.len - 1];
    return std.mem.endsWith(u8, label, name) and
        (label.len == name.len or label[label.len - name.len - 1] == '.');
}

fn hashBody(source: []const u8, range: Range) u64 {
    var hash: u64 = 0xcbf29ce484222325;
    var lines = std.mem.splitScalar(u8, source[range.start..range.end], '\n');
    while (lines.next()) |line| {
        const instruction = instructionLine(line) orelse continue;
        for (instruction) |byte| {
            hash = (hash ^ byte) *% 0x100000001b3;
        }
        hash = (hash ^ '\n') *% 0x100000001b3;
    }
    return hash;
}

/// The instruction part of an assembly line, or null for a label, a directive,
/// or a comment.
fn instructionLine(line: []const u8) ?[]const u8 {
    const trimmed = std.mem.trim(u8, line, " \t\r");
    if (trimmed.len == 0) return null;
    if (trimmed[0] == '.' or trimmed[0] == '#' or trimmed[0] == '/') return null;
    if (trimmed[trimmed.len - 1] == ':') return null;
    return trimmed;
}

fn firstWord(line: []const u8) []const u8 {
    return line[0 .. std.mem.findAny(u8, line, " \t") orelse line.len];
}

fn isConditionalBranch(target: []const u8, mnemonic: []const u8) bool {
    if (std.mem.eql(u8, target, "aarch64")) {
        if (std.mem.startsWith(u8, mnemonic, "b.")) return true;
        for ([_][]const u8{ "cbz", "cbnz", "tbz", "tbnz" }) |branch| {
            if (std.mem.eql(u8, mnemonic, branch)) return true;
        }
        return false;
    }

    // x86_64: every jump except the unconditional `jmp` is conditional. The
    // loop family is conditional too.
    if (std.mem.startsWith(u8, mnemonic, "loop")) return true;
    return std.mem.startsWith(u8, mnemonic, "j") and !std.mem.eql(u8, mnemonic, "jmp");
}

fn isConditionalMove(target: []const u8, mnemonic: []const u8) bool {
    if (std.mem.eql(u8, target, "aarch64")) {
        for ([_][]const u8{ "csel", "csinc", "csinv", "csneg", "cset", "csetm" }) |move| {
            if (std.mem.eql(u8, mnemonic, move)) return true;
        }
        return false;
    }
    return std.mem.startsWith(u8, mnemonic, "cmov");
}

fn fail(comptime fmt: []const u8, args: anytype) noreturn {
    print("FAIL: " ++ fmt ++ "\n", args);
    std.process.exit(1);
}
