const std = @import("std");
const Io = std.Io;

const term = @import("stdx").term;

test "wrap one value in a style" {
    var buffer: [64]u8 = undefined;
    var w: Io.Writer = .fixed(&buffer);

    const palette: term.Palette = .{ .enabled = true };
    try w.writeAll("status: ");
    try palette.paint(&w, .green, "ok");
    try std.testing.expectEqualStrings("status: \x1b[32mok\x1b[0m", w.buffered());
}

test "hold one style across several writes" {
    var buffer: [64]u8 = undefined;
    var w: Io.Writer = .fixed(&buffer);

    const palette: term.Palette = .{ .enabled = true };
    try palette.begin(&w, .dim);
    try w.writeAll("user=");
    try palette.end(&w, .dim);
    try w.writeAll("root");
    try std.testing.expectEqualStrings("\x1b[2muser=\x1b[0mroot", w.buffered());
}

test "a disabled palette writes no escape bytes" {
    var buffer: [64]u8 = undefined;
    var w: Io.Writer = .fixed(&buffer);

    const palette: term.Palette = .init;
    try palette.paint(&w, .red, "failed");
    try std.testing.expectEqualStrings("failed", w.buffered());
}
