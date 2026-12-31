const std = @import("std");

const memchr = @import("stdx").memchr;

test "find delimiters and count them" {
    const line = "name=value\r\n";
    try std.testing.expectEqual(@as(?usize, 4), memchr.find(line, '='));
    try std.testing.expectEqual(@as(?usize, 10), memchr.find3(line, '\r', '\n', 'z'));
    try std.testing.expectEqual(@as(?usize, 0), memchr.find2(line, 'n', 'x'));
    try std.testing.expectEqual(@as(?usize, 11), memchr.rfind2(line, '\r', '\n'));
    try std.testing.expectEqual(@as(?usize, 9), memchr.rfind(line, 'e'));
    try std.testing.expectEqual(@as(?usize, 1), memchr.count(line, '='));
    try std.testing.expectEqual(@as(?usize, null), memchr.find(line, 0));
    try std.testing.expectEqual(@as(?usize, null), memchr.rfind3(line, 0, 1, 2));
}
