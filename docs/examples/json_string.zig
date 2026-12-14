const std = @import("std");
const Io = std.Io;

const jsonx = @import("stdx").json;

test "encode JSON strings in one pass with UTF-8 replacement and caps" {
    var buf: [128]u8 = undefined;
    var w: Io.Writer = .fixed(&buf);

    // Invalid UTF-8 becomes \uFFFD instead of an integer array.
    try jsonx.writeString(&w, "ok\xff\"end");
    try std.testing.expectEqualStrings("\"ok\\uFFFD\\\"end\"", w.buffered());

    // Output-byte cap stops on a UTF-8 codepoint boundary.
    w = .fixed(&buf);
    try jsonx.writeStringLimited(&w, "ab\xc3\xa9\xe2\x82\xac", 5);
    try std.testing.expectEqualStrings("\"ab\xc3\xa9\"", w.buffered());

    // Stream formatted bytes into one quoted JSON string.
    w = .fixed(&buf);
    var stage: [32]u8 = undefined;
    var sw: jsonx.StringWriter = .init(&w, &stage);
    try sw.writer.print("user=\"{s}\"", .{"ada"});
    try sw.finish();
    try std.testing.expectEqualStrings("\"user=\\\"ada\\\"\"", w.buffered());
}
