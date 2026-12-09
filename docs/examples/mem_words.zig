const std = @import("std");
const memx = @import("stdx").mem;

// The byte class that makes `source_env` and `realpath.dirname` single names.
const shell = memx.isShellNameByte;

const script =
    \\use nixpkgs
    \\source_env .envrc.local
    \\realpath.dirname "$0"
;

test "a name is a whole word" {
    // `_` and `.` continue a shell name, so `source_env` is not a mention of
    // `source`, and neither half of `realpath.dirname` is a name alone.
    try std.testing.expect(memx.findWord(script, "source", shell) == null);
    try std.testing.expect(memx.findWord(script, "source_env", shell) != null);
    try std.testing.expect(memx.findWord(script, "realpath", shell) == null);
    try std.testing.expect(memx.findWord(script, "realpath.dirname", shell) != null);
}

test "walk the names the script mentions" {
    var names = memx.tokenizeWords(shell, script);
    try std.testing.expectEqualStrings("use", names.next().?);
    try std.testing.expectEqualStrings("nixpkgs", names.next().?);
    try std.testing.expectEqualStrings("source_env", names.next().?);
    try std.testing.expectEqualStrings(".envrc.local", names.next().?);
    try std.testing.expectEqualStrings("realpath.dirname", names.next().?);
    // A digit is a name byte too, so `$0` yields `0`.
    try std.testing.expectEqualStrings("0", names.next().?);
    try std.testing.expect(names.next() == null);
}
