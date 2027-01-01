const std = @import("std");
const testing = std.testing;

const utf8 = @import("stdx").utf8;

// A message read in pieces, where one piece ends inside a codepoint. The
// state carries the position, so no byte is checked twice and no buffer
// holds the half of a codepoint.
test "a message that arrives in pieces" {
    const message = "caf\xC3\xA9 \xF0\x9F\xA6\x8E";
    var state: utf8.State = .init;

    // The first piece stops after the lead byte of the two-byte codepoint.
    try testing.expectEqual(@as(usize, 4), state.feed(message[0..4]));
    try testing.expect(!state.complete());

    try testing.expectEqual(message.len - 4, state.feed(message[4..]));
    try testing.expect(state.complete());
}

// A byte that does not extend the sequence fails the state, and it stays
// failed for every piece after it.
test "a bad byte fails once" {
    var state: utf8.State = .init;
    try testing.expectEqual(@as(usize, 3), state.feed("abc\xE4x"));
    try testing.expect(!state.ok());
    try testing.expectEqual(@as(usize, 0), state.feed("more"));
}
