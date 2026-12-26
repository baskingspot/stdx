const std = @import("std");

const term = @import("stdx").term;

test "resolve color from the choice and the environment" {
    // `resolve` is the whole rule over explicit inputs: the color choice,
    // whether the output is a terminal, and the three environment values.
    const choice: term.Choice = try .parse("auto");
    try std.testing.expect(term.resolve(choice, false, null, "1", "xterm-256color"));

    // An explicit choice ignores the environment and the terminal.
    try std.testing.expect(term.resolve(.always, false, "1", null, "dumb"));
    try std.testing.expect(!term.resolve(.never, true, null, "1", "xterm-256color"));

    // Under auto, NO_COLOR wins, CLICOLOR_FORCE overrides a pipe, TERM=dumb
    // turns color off, and otherwise the terminal decides.
    try std.testing.expect(!term.resolve(.auto, true, "1", "1", "xterm-256color"));
    try std.testing.expect(!term.resolve(.auto, true, null, null, "dumb"));
    try std.testing.expect(term.resolve(.auto, true, null, null, "xterm-256color"));

    // The decision is the palette's one flag.
    const palette: term.Palette = .{
        .enabled = term.resolve(.auto, true, null, null, "xterm-256color"),
    };
    try std.testing.expect(palette.enabled);
}

test "detect a palette from a file and an environment lookup" {
    const Environment = struct {
        const Self = @This();

        pub fn get(_: Self, name: []const u8) ?[]const u8 {
            if (std.mem.eql(u8, name, "CLICOLOR_FORCE")) return "1";
            return null;
        }
    };

    // `detect` reads NO_COLOR, CLICOLOR_FORCE, and TERM through `get`, and
    // the terminal status from the file. A program calls it once at startup.
    const palette: term.Palette = .detect(.auto, std.testing.io, .stdout(), Environment{});
    try std.testing.expect(palette.enabled);
}
