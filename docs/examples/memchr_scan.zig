const std = @import("std");
const testing = std.testing;

const memchr = @import("stdx").memchr;

test "find delimiters and count them" {
    const line = "name=value\r\n";
    try testing.expectEqual(@as(?usize, 4), memchr.find(line, '='));
    try testing.expectEqual(@as(?usize, 10), memchr.find3(line, '\r', '\n', 'z'));
    try testing.expectEqual(@as(?usize, 0), memchr.find2(line, 'n', 'x'));
    try testing.expectEqual(@as(?usize, 11), memchr.rfind2(line, '\r', '\n'));
    try testing.expectEqual(@as(?usize, 9), memchr.rfind(line, 'e'));
    try testing.expectEqual(@as(?usize, 1), memchr.count(line, '='));
    try testing.expectEqual(@as(?usize, null), memchr.find(line, 0));
    try testing.expectEqual(@as(?usize, null), memchr.rfind3(line, 0, 1, 2));
}
