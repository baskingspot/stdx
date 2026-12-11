const std = @import("std");

const expand = @import("stdx").shell.expand;

// A format that carries variable references needs the syntax and nothing
// else. `next` scans the bytes after a `$` and names one reference.
const source = "$FOO ${BAR} $$ ${OOF and a trailing $";

test "find one reference at a time" {
    const expected =
        \\name="FOO" consumed=4
        \\name="BAR" consumed=6
        \\name="$" consumed=2
        \\name="" consumed=2
        \\trailing $ has no reference
        \\
    ;

    var report: [128]u8 = undefined;
    var writer: std.Io.Writer = .fixed(&report);

    var i: usize = 0;
    while (i < source.len) {
        if (source[i] != '$') {
            i += 1;
            continue;
        }
        // `next` takes the bytes after the dollar. A string that ends at the
        // dollar has no reference to return.
        const reference = expand.next(source[i + 1 ..]) orelse {
            try writer.writeAll("trailing $ has no reference\n");
            break;
        };
        // `consumed` counts from the dollar, so the caller resumes there.
        try writer.print("name=\"{s}\" consumed={d}\n", .{ reference.name, reference.consumed });
        i += reference.consumed;
    }

    try std.testing.expectEqualStrings(expected, writer.buffered());
}

// `write` takes any type with `push` and `pushSlice`. A fixed array and a
// cursor is all it needs, so the output stays the caller's.
const Buffer = struct {
    bytes: []u8,
    written: usize,

    pub fn push(self: *Buffer, byte: u8) expand.Error!void {
        if (self.written == self.bytes.len) return error.NoSpaceLeft;
        self.bytes[self.written] = byte;
        self.written += 1;
    }

    pub fn pushSlice(self: *Buffer, bytes: []const u8) expand.Error!void {
        if (bytes.len > self.bytes.len - self.written) return error.NoSpaceLeft;
        @memcpy(self.bytes[self.written..][0..bytes.len], bytes);
        self.written += bytes.len;
    }
};

// The lookup decides what a name means. This one knows two names and
// answers null for the rest.
const Environment = struct {
    const Variable = struct {
        name: []const u8,
        value: []const u8,
    };

    variables: []const Variable,

    pub fn get(self: *const Environment, name: []const u8) ?[]const u8 {
        for (self.variables) |variable| {
            if (std.mem.eql(u8, variable.name, name)) return variable.value;
        }
        return null;
    }
};

test "write through a lookup" {
    const environment: Environment = .{ .variables = &.{
        .{ .name = "FOO", .value = "foo" },
        .{ .name = "BAR", .value = "bar" },
    } };

    var bytes: [32]u8 = undefined;
    var buffer: Buffer = .{ .bytes = &bytes, .written = 0 };
    try expand.write(
        &buffer,
        "a=$FOO b=${BAR} c=$MISSING d=$$",
        &environment,
        Environment.get,
    );

    // A null answer leaves the reference as written, so an unknown name costs
    // one lookup and changes nothing. `$$` names `$`, which this lookup does
    // not know either.
    try std.testing.expectEqualStrings(
        "a=foo b=bar c=$MISSING d=$$",
        buffer.bytes[0..buffer.written],
    );

    // The buffer is the caller's, so a value that does not fit is an error
    // and not an allocation.
    var small: [2]u8 = undefined;
    var full: Buffer = .{ .bytes = &small, .written = 0 };
    try std.testing.expectError(
        error.NoSpaceLeft,
        expand.write(&full, "a$FOO", &environment, Environment.get),
    );
    try std.testing.expectEqualStrings("a", full.bytes[0..full.written]);
}
