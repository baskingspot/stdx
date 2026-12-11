const std = @import("std");
const stdx = @import("stdx");

const memx = stdx.mem;
// The byte class that makes `source_env` and `realpath.dirname` single names.
const name_byte = stdx.shell.isNameByte;

const script =
    \\use nixpkgs
    \\source_env .envrc.local
    \\realpath.dirname "$0"
;

test "a name is a whole word" {
    // `_` and `.` continue a shell name, so `source_env` is not a mention of
    // `source`, and neither half of `realpath.dirname` is a name alone.
    try std.testing.expect(memx.findWord(script, "source", name_byte) == null);
    try std.testing.expect(memx.findWord(script, "source_env", name_byte) != null);
    try std.testing.expect(memx.findWord(script, "realpath", name_byte) == null);
    try std.testing.expect(memx.findWord(script, "realpath.dirname", name_byte) != null);
}

test "walk the names the script mentions" {
    var names = memx.tokenizeWords(name_byte, script);
    try std.testing.expectEqualStrings("use", names.next().?);
    try std.testing.expectEqualStrings("nixpkgs", names.next().?);
    try std.testing.expectEqualStrings("source_env", names.next().?);
    try std.testing.expectEqualStrings(".envrc.local", names.next().?);
    try std.testing.expectEqualStrings("realpath.dirname", names.next().?);
    // A digit is a name byte too, so `$0` yields `0`.
    try std.testing.expectEqualStrings("0", names.next().?);
    try std.testing.expect(names.next() == null);
}
