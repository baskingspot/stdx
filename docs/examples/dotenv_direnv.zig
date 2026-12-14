const std = @import("std");

const dotenv = @import("stdx").dotenv;

// The environment direnv would see. The parser never reads the process
// environment; the caller supplies the lookup.
const Environment = struct {
    home: []const u8,

    pub fn get(self: *const Environment, name: []const u8) ?[]const u8 {
        if (std.mem.eql(u8, name, "HOME")) return self.home;
        return null;
    }
};

test "read the dialect direnv accepts" {
    const source =
        \\export PORT=8080
        \\HOST=localhost:${PORT}
        \\DATA=$HOME/data
        \\LITERAL='$HOME'
        \\
    ;

    // The ruby dialect joins and decodes values in `scratch`. Expansion is a
    // second layer with its own buffer, because an expanded value can be
    // longer than the source.
    var entries: [8]dotenv.Entry = undefined;
    var scratch: [source.len * 2]u8 = undefined;
    var expanded: [256]u8 = undefined;

    const environment: Environment = .{ .home = "/srv/app" };
    const doc = try dotenv.parseExpanded(
        source,
        &entries,
        &scratch,
        &expanded,
        &environment,
        .{ .dialect = .ruby },
    );

    try std.testing.expectEqualStrings("8080", doc.get("PORT").?);
    try std.testing.expectEqualStrings("localhost:8080", doc.get("HOST").?);
    try std.testing.expectEqualStrings("/srv/app/data", doc.get("DATA").?);
    try std.testing.expectEqualStrings("$HOME", doc.get("LITERAL").?);
}
