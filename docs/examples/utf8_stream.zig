const std = @import("std");
const utf8 = @import("stdx").utf8;

// A message read in pieces, where one piece ends inside a codepoint. The
// validator carries the state, so no byte is checked twice and no buffer
// holds the half a codepoint.
test "a message that arrives in pieces" {
    const message = "caf\xC3\xA9 \xF0\x9F\xA6\x8E";
    var validator: utf8.Validator = .init;

    // The first piece stops after the lead byte of the two-byte codepoint.
    try std.testing.expectEqual(@as(usize, 4), validator.feed(message[0..4]));
    try std.testing.expect(!validator.done());

    try std.testing.expectEqual(message.len - 4, validator.feed(message[4..]));
    try std.testing.expect(validator.done());
}

// A byte that does not extend the sequence fails the validator, and it stays
// failed for every chunk after it.
test "a bad byte fails once" {
    var validator: utf8.Validator = .init;
    try std.testing.expectEqual(@as(usize, 3), validator.feed("abc\xE4x"));
    try std.testing.expect(!validator.done());
    try std.testing.expectEqual(@as(usize, 0), validator.feed("more"));
}
