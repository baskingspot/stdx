const std = @import("std");

const utf8 = @import("stdx").utf8;

// A document is valid UTF-8, or one byte breaks a sequence and the prefix
// before it says where.
test "validate a buffer" {
    try std.testing.expect(utf8.validate("caf\xC3\xA9"));
    try std.testing.expectEqual(@as(usize, 3), utf8.validUpTo("abc\x80"));
}

// A codepoint that the buffer cuts short is not valid on its own, so the
// answer points at the start of the sequence.
test "a partial codepoint at the end is a failure" {
    try std.testing.expectEqual(@as(usize, 1), utf8.validUpTo("a\xE4\xB8"));
    try std.testing.expectEqual(@as(usize, 0), utf8.validUpTo("\xED\xA0\x80"));
}
