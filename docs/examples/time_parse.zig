const std = @import("std");
const testing = std.testing;

const timex = @import("stdx").time;

test "parse the timeout text a config file carries" {
    const timeout: timex.Duration = try .parse("1m30s");
    try testing.expectEqual(@as(u64, 90), timeout.toSeconds());

    const fractional: timex.Duration = try .parse("1.5s");
    try testing.expectEqual(@as(u64, 1500), fractional.toMilliseconds());

    // A fraction is allowed on any component, not only the last.
    const mixed: timex.Duration = try .parse("1.5h30m");
    try testing.expectEqual(@as(u64, 2 * std.time.s_per_hour), mixed.toSeconds());

    // A std wait takes the parsed value without a fallible conversion.
    const wait: std.Io.Duration = (try timex.Duration.parse("250ms")).toStd();
    try testing.expectEqual(@as(i96, 250 * std.time.ns_per_ms), wait.nanoseconds);
}

test "the error names what failed" {
    try testing.expectError(error.InvalidSyntax, timex.Duration.parse(""));
    try testing.expectError(error.MissingUnit, timex.Duration.parse("5"));
    try testing.expectError(error.InvalidUnit, timex.Duration.parse("5x"));
    try testing.expectError(error.Negative, timex.Duration.parse("-5s"));
    try testing.expectError(error.Overflow, timex.Duration.parse("18446744073709551616ns"));
}

test "a literal parses at compile time" {
    const retry: timex.Duration = .parseComptime("250ms");
    try testing.expectEqual(@as(u64, 250), retry.toMilliseconds());
}
