const std = @import("std");

const memmem = @import("stdx").memmem;

const text = "the needle is here, and again: needle";

test "find and rfind exact bytes" {
    try std.testing.expectEqual(@as(?usize, 4), memmem.find(text, "needle"));
    try std.testing.expectEqual(@as(?usize, 31), memmem.rfind(text, "needle"));
    try std.testing.expectEqual(@as(?usize, null), memmem.find(text, "needles"));
}

test "reuse one Finder over many haystacks" {
    const finder: memmem.Finder = .init("needle");
    try std.testing.expectEqual(@as(?usize, 4), finder.find("the needle is here"));
    try std.testing.expectEqual(@as(?usize, null), finder.find("no match here"));
}
