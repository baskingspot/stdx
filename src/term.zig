//! ANSI text styling and the rule for when to emit it.
//!
//! A `Palette` is a plain value: `enabled` decides whether escape sequences
//! are written, so tests turn color off without touching the environment.
//! `Style` is the small SGR palette and its escapes. `resolve` is the color
//! decision as a pure function over a `Choice`, whether the output is a
//! terminal, and the `NO_COLOR`, `CLICOLOR_FORCE`, and `TERM` values.
//! `Palette.detect` reads those from an `Io.File` and an environment lookup.

const std = @import("std");
const Io = std.Io;
const testing = std.testing;

/// The SGR reset sequence written after a styled run.
pub const reset = "\x1b[0m";

/// The small SGR palette: text attributes and foreground colors.
pub const Style = enum {
    /// No escape sequence: the text is written unchanged.
    plain,
    bold,
    dim,
    red,
    green,
    yellow,
    cyan,
    magenta,
    bold_red,

    /// The SGR sequence that starts this style. Empty for `plain`.
    pub fn escape(self: Style) []const u8 {
        return switch (self) {
            .plain => "",
            .bold => "\x1b[1m",
            .dim => "\x1b[2m",
            .red => "\x1b[31m",
            .green => "\x1b[32m",
            .yellow => "\x1b[33m",
            .cyan => "\x1b[36m",
            .magenta => "\x1b[35m",
            .bold_red => "\x1b[1;31m",
        };
    }
};

/// The `--color` choice: `auto` follows the terminal and the environment,
/// and `always` and `never` ignore both.
pub const Choice = enum {
    auto,
    always,
    never,

    /// The only failure of `parse`.
    pub const ParseError = error{
        /// Text other than `auto`, `always`, or `never`.
        InvalidValue,
    };

    /// Parse `auto`, `always`, or `never`.
    pub fn parse(raw: []const u8) ParseError!Choice {
        return std.meta.stringToEnum(Choice, raw) orelse error.InvalidValue;
    }
};

/// Whether color is enabled for `choice` when `tty` reports whether the
/// output file is a terminal.
///
/// `always` and `never` ignore every other input. Under `auto`, a non-empty
/// `NO_COLOR` wins over everything, a `CLICOLOR_FORCE` value other than
/// empty or `0` enables color, `TERM=dumb` disables it, and the terminal
/// status decides the rest.
pub fn resolve(
    choice: Choice,
    tty: bool,
    no_color: ?[]const u8,
    clicolor_force: ?[]const u8,
    term: ?[]const u8,
) bool {
    return switch (choice) {
        .always => true,
        .never => false,
        .auto => blk: {
            if (no_color) |value| {
                if (value.len > 0) break :blk false;
            }
            if (clicolor_force) |value| {
                if (value.len > 0 and !std.mem.eql(u8, value, "0")) break :blk true;
            }
            if (term) |value| {
                if (std.mem.eql(u8, value, "dumb")) break :blk false;
            }
            break :blk tty;
        },
    };
}

/// A styling decision with a writer's escape sequences gated on one flag.
/// `enabled = false` writes text without escape bytes.
pub const Palette = struct {
    /// Whether `begin`, `paint`, and `end` write escape sequences.
    enabled: bool,

    /// Color off: the palette a caller starts from before resolving one.
    pub const init: Palette = .{ .enabled = false };

    /// Write `text` in `style`: `begin`, the text, and `end`. A disabled
    /// palette or `plain` writes the text alone.
    pub fn paint(
        self: Palette,
        w: *Io.Writer,
        style: Style,
        text: []const u8,
    ) Io.Writer.Error!void {
        try self.begin(w, style);
        try w.writeAll(text);
        try self.end(w, style);
    }

    /// Write the opening sequence for `style`, so several writes share one
    /// style until `end`. A disabled palette or `plain` writes nothing.
    pub fn begin(self: Palette, w: *Io.Writer, style: Style) Io.Writer.Error!void {
        if (!self.enabled or style == .plain) return;
        try w.writeAll(style.escape());
    }

    /// Write the reset sequence after a run that `begin` started. A
    /// disabled palette or `plain` writes nothing.
    pub fn end(self: Palette, w: *Io.Writer, style: Style) Io.Writer.Error!void {
        if (!self.enabled or style == .plain) return;
        try w.writeAll(reset);
    }

    /// Resolve a palette for a live process: `choice` against whether
    /// `file` is a terminal and the `NO_COLOR`, `CLICOLOR_FORCE`, and
    /// `TERM` values from `environment`.
    ///
    /// `environment` is any value with
    /// `pub fn get(self, name: []const u8) ?[]const u8`, such as a
    /// `std.process.Environ.Map`. A terminal-status failure counts as not a
    /// terminal.
    pub fn detect(choice: Choice, io: Io, file: Io.File, environment: anytype) Palette {
        const tty = file.isTty(io) catch false;
        return .{ .enabled = resolve(
            choice,
            tty,
            environment.get("NO_COLOR"),
            environment.get("CLICOLOR_FORCE"),
            environment.get("TERM"),
        ) };
    }
};

test Style {
    try testing.expectEqualStrings("", Style.plain.escape());
    try testing.expectEqualStrings("\x1b[1m", Style.bold.escape());
    try testing.expectEqualStrings("\x1b[2m", Style.dim.escape());
    try testing.expectEqualStrings("\x1b[31m", Style.red.escape());
    try testing.expectEqualStrings("\x1b[32m", Style.green.escape());
    try testing.expectEqualStrings("\x1b[33m", Style.yellow.escape());
    try testing.expectEqualStrings("\x1b[36m", Style.cyan.escape());
    try testing.expectEqualStrings("\x1b[35m", Style.magenta.escape());
    try testing.expectEqualStrings("\x1b[1;31m", Style.bold_red.escape());
    try testing.expectEqualStrings("\x1b[0m", reset);
}

test Palette {
    const on: Palette = .{ .enabled = true };

    var buffer: [64]u8 = undefined;
    var w: Io.Writer = .fixed(&buffer);
    try on.paint(&w, .red, "x");
    try testing.expectEqualStrings("\x1b[31mx\x1b[0m", w.buffered());

    // paint writes the same bytes as begin, the text, and end.
    var manual_buffer: [64]u8 = undefined;
    var manual: Io.Writer = .fixed(&manual_buffer);
    try on.begin(&manual, .red);
    try manual.writeAll("x");
    try on.end(&manual, .red);
    try testing.expectEqualStrings(w.buffered(), manual.buffered());

    // Disabled and plain write no escape bytes.
    var off_buffer: [64]u8 = undefined;
    var off_w: Io.Writer = .fixed(&off_buffer);
    const off: Palette = .init;
    try off.paint(&off_w, .red, "x");
    try testing.expectEqualStrings("x", off_w.buffered());

    var plain_buffer: [64]u8 = undefined;
    var plain_w: Io.Writer = .fixed(&plain_buffer);
    try on.paint(&plain_w, .plain, "x");
    try testing.expectEqualStrings("x", plain_w.buffered());

    // begin and end hold one style across several writes.
    var run_buffer: [64]u8 = undefined;
    var run_w: Io.Writer = .fixed(&run_buffer);
    try on.begin(&run_w, .bold);
    try run_w.writeAll("a");
    try on.end(&run_w, .bold);
    try on.begin(&run_w, .dim);
    try run_w.writeAll("b");
    try on.end(&run_w, .dim);
    try testing.expectEqualStrings("\x1b[1ma\x1b[0m\x1b[2mb\x1b[0m", run_w.buffered());
}

test resolve {
    try testing.expect(resolve(.auto, true, null, null, "xterm-256color"));
    try testing.expect(!resolve(.auto, false, null, null, "xterm-256color"));
    try testing.expect(!resolve(.auto, true, "1", null, "xterm-256color"));
    try testing.expect(!resolve(.auto, false, "1", "1", "xterm-256color"));
    try testing.expect(resolve(.auto, false, null, "1", "xterm-256color"));
    try testing.expect(!resolve(.auto, false, null, "0", "xterm-256color"));
    try testing.expect(!resolve(.auto, false, null, "", "xterm-256color"));
    try testing.expect(!resolve(.auto, true, null, null, "dumb"));
    // An empty NO_COLOR does not disable color.
    try testing.expect(resolve(.auto, true, "", null, "xterm-256color"));
}

test "explicit choices ignore the environment" {
    try testing.expect(resolve(.always, false, "1", null, "dumb"));
    try testing.expect(!resolve(.never, true, null, "1", "xterm-256color"));
}

test Choice {
    try testing.expectEqual(Choice.auto, try Choice.parse("auto"));
    try testing.expectEqual(Choice.always, try Choice.parse("always"));
    try testing.expectEqual(Choice.never, try Choice.parse("never"));
    try testing.expectError(error.InvalidValue, Choice.parse("sometimes"));
    try testing.expectError(error.InvalidValue, Choice.parse(""));
}

test "Palette.detect reads the environment lookup" {
    const Environment = struct {
        const Self = @This();

        pub fn get(_: Self, name: []const u8) ?[]const u8 {
            if (std.mem.eql(u8, name, "CLICOLOR_FORCE")) return "1";
            return null;
        }
    };

    // CLICOLOR_FORCE=1 enables color whether or not the test output is a
    // terminal.
    const forced: Palette = .detect(.auto, testing.io, .stdout(), Environment{});
    try testing.expect(forced.enabled);

    // An explicit choice ignores the environment.
    const never: Palette = .detect(.never, testing.io, .stdout(), Environment{});
    try testing.expect(!never.enabled);
}
