const std = @import("std");
const Io = std.Io;

const shell = @import("stdx").shell;

test "quote a value for eval" {
    var buffer: [128]u8 = undefined;
    var w: Io.Writer = .fixed(&buffer);

    // The shell reads this back as one value, quote and all.
    try w.writeAll("export FOO=");
    try shell.quote(.bash, &w, "a b'c");
    try w.writeAll(";");
    try std.testing.expectEqualStrings("export FOO=$'a b\\'c';", w.buffered());
}

test "a fish PATH is a list of quoted words" {
    var buffer: [128]u8 = undefined;
    var w: Io.Writer = .fixed(&buffer);

    // Fish stores PATH as a list. Split the value in the caller, then quote
    // each component: the colon is a separator, not part of a word.
    try w.writeAll("set -x -g PATH");
    var components = std.mem.splitScalar(u8, "/a b:/c", ':');
    while (components.next()) |component| {
        try w.writeAll(" ");
        try shell.quote(.fish, &w, component);
    }
    try w.writeAll(";");
    try std.testing.expectEqualStrings("set -x -g PATH '/a b' '/c';", w.buffered());
}

test "format a word through shell.word" {
    var buffer: [64]u8 = undefined;
    var w: Io.Writer = .fixed(&buffer);
    try w.print("export BAR={f};", .{shell.word(.posix, "a b")});
    try std.testing.expectEqualStrings("export BAR='a b';", w.buffered());
}
