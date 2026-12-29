//! The suggestion for a name that zwanzig does not know: a rule name, a command line flag
//! or a key of the config file.

const std = @import("std");

const max_name_len = 64;

fn editDistance(a: []const u8, b: []const u8) usize {
    std.debug.assert(b.len <= max_name_len);
    var row: [max_name_len + 1]usize = undefined;
    for (0..b.len + 1) |j| row[j] = j;
    for (a, 1..) |a_char, i| {
        var diagonal = row[0];
        row[0] = i;
        for (b, 1..) |b_char, j| {
            const substitution = diagonal + @intFromBool(a_char != b_char);
            diagonal = row[j];
            row[j] = @min(substitution, @min(row[j], row[j - 1]) + 1);
        }
    }
    return row[b.len];
}

/// Returns the known name that the user most probably meant: one that differs in a few
/// characters (`todoo`), or one that is the start of `name` or starts with it
/// (`todo-comment`, `empty-catch`). Returns null when no known name is near.
pub fn closest(known: []const []const u8, name: []const u8) ?[]const u8 {
    if (name.len == 0 or name.len > max_name_len) return null;

    var best: ?[]const u8 = null;
    var best_distance: usize = std.math.maxInt(usize);
    for (known) |candidate| {
        if (candidate.len > max_name_len) continue;
        const shorter = @min(name.len, candidate.len);
        const distance = editDistance(name, candidate);
        const is_typo = distance <= @max(1, shorter / 3);
        const is_prefix = shorter >= 3 and std.mem.eql(u8, name[0..shorter], candidate[0..shorter]);
        if (!is_typo and !is_prefix) continue;
        if (distance < best_distance) {
            best = candidate;
            best_distance = distance;
        }
    }
    return best;
}

const test_names = [_][]const u8{
    "empty-catch-engine",
    "empty-defer",
    "todo",
    "unreachable-code",
    "unreachable-code-engine",
    "unused-decl",
    "unused-parameter",
};

fn expectClosest(expected: ?[]const u8, name: []const u8) !void {
    const actual = closest(&test_names, name);
    if (expected) |want| {
        try std.testing.expectEqualStrings(want, actual orelse return error.TestExpectedSuggestion);
    } else {
        try std.testing.expectEqual(@as(?[]const u8, null), actual);
    }
}

test "closest: typing errors" {
    try expectClosest("todo", "todoo");
    try expectClosest("todo", "tdo");
    try expectClosest("unused-decl", "unused_decl");
    try expectClosest("unused-parameter", "unused-paramter");
    try expectClosest("empty-defer", "empty-deferr");
}

test "closest: a name that is the start of a known name, or starts with one" {
    try expectClosest("todo", "todo-comment");
    try expectClosest("empty-catch-engine", "empty-catch");
    try expectClosest("unused-parameter", "unused-param");
    try expectClosest("unreachable-code", "unreachable");
}

test "closest: no suggestion for a name that is far from every known name" {
    try expectClosest(null, "no-such-rule");
    try expectClosest(null, "line-length");
    try expectClosest(null, "");
    try expectClosest(null, "to");
    const too_long: [max_name_len + 1]u8 = @splat('x');
    try expectClosest(null, &too_long);
}
