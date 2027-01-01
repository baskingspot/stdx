const std = @import("std");
const testing = std.testing;

const memmem = @import("stdx").memmem;

const text = "the needle is here, and again: needle";

test "find and rfind exact bytes" {
    try testing.expectEqual(@as(?usize, 4), memmem.find(text, "needle"));
    try testing.expectEqual(@as(?usize, 31), memmem.rfind(text, "needle"));
    try testing.expectEqual(@as(?usize, null), memmem.find(text, "needles"));
}

test "reuse one Finder over many haystacks" {
    const finder: memmem.Finder = .init("needle");
    try testing.expectEqual(@as(?usize, 4), finder.find("the needle is here"));
    try testing.expectEqual(@as(?usize, null), finder.find("no match here"));
}
