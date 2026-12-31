//! Names of rules that are now part of another rule. They stay valid for one release, so that a
//! command line, a config file or a suppression comment that has one keeps working.

const std = @import("std");

pub const Renamed = struct { old: []const u8, current: []const u8 };

pub const renamed = [_]Renamed{
    .{ .old = "return-local-ptr", .current = "stack-escape-engine" },
};

/// The rule that does the work of the old rule `name`, or null when `name` is not an old name.
pub fn replacement(name: []const u8) ?[]const u8 {
    for (renamed) |rule| {
        if (std.mem.eql(u8, rule.old, name)) return rule.current;
    }
    return null;
}

pub fn currentName(name: []const u8) []const u8 {
    return replacement(name) orelse name;
}

test "currentName: maps an old name and keeps the others" {
    try std.testing.expectEqualStrings("stack-escape-engine", currentName("return-local-ptr"));
    try std.testing.expectEqualStrings("stack-escape-engine", currentName("stack-escape-engine"));
    try std.testing.expectEqualStrings("no-such-rule", currentName("no-such-rule"));
}
