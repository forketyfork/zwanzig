//! Validation of the rule names that the user gives on the command line and in the config
//! file. A name that zwanzig does not know would otherwise select nothing, and a run with
//! `--do` and a mistyped name would look like a clean result.

const std = @import("std");
const RuleFilter = @import("../rule_filter.zig").RuleFilter;

/// Where a rule name comes from, for the error message.
pub const Origin = union(enum) {
    do_flag,
    skip_flag,
    /// The payload is the path of the config file.
    enabled_rules: []const u8,
    disabled_rules: []const u8,
};

const max_suggestion_len = 64;

/// The only place that decides whether a name selects a rule. A name that is accepted
/// without being a registered rule, such as the old name of a renamed rule, belongs here.
fn isKnown(known: []const []const u8, name: []const u8) bool {
    for (known) |known_name| {
        if (std.mem.eql(u8, known_name, name)) return true;
    }
    return false;
}

/// Returns the first name of the filter that is not in `known`.
pub fn firstUnknown(known: []const []const u8, filter: RuleFilter) ?[]const u8 {
    const names = switch (filter) {
        .none => return null,
        .allowlist => |list| list,
        .blocklist => |list| list,
    };
    for (names) |name| {
        if (!isKnown(known, name)) return name;
    }
    return null;
}

fn editDistance(a: []const u8, b: []const u8) usize {
    std.debug.assert(b.len <= max_suggestion_len);
    var row: [max_suggestion_len + 1]usize = undefined;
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
pub fn closestName(known: []const []const u8, name: []const u8) ?[]const u8 {
    if (name.len == 0 or name.len > max_suggestion_len) return null;

    var best: ?[]const u8 = null;
    var best_distance: usize = std.math.maxInt(usize);
    for (known) |candidate| {
        if (candidate.len > max_suggestion_len) continue;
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

pub fn writeUnknownRule(
    writer: *std.Io.Writer,
    known: []const []const u8,
    name: []const u8,
    origin: Origin,
) std.Io.Writer.Error!void {
    try writer.print("Error: unknown rule '{s}' in ", .{name});
    switch (origin) {
        .do_flag => try writer.writeAll("--do"),
        .skip_flag => try writer.writeAll("--skip"),
        .enabled_rules => |config_path| try writer.print("\"enabled_rules\" of {s}", .{config_path}),
        .disabled_rules => |config_path| try writer.print("\"disabled_rules\" of {s}", .{config_path}),
    }
    if (closestName(known, name)) |suggestion| {
        try writer.print("; did you mean '{s}'?", .{suggestion});
    }
    try writer.writeAll("\nKnown rules: ");
    for (known, 0..) |known_name, i| {
        if (i > 0) try writer.writeAll(", ");
        try writer.writeAll(known_name);
    }
    try writer.writeAll("\n");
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

test "firstUnknown: accepts known names and no filter" {
    try std.testing.expectEqual(@as(?[]const u8, null), firstUnknown(&test_names, .none));
    try std.testing.expectEqual(
        @as(?[]const u8, null),
        firstUnknown(&test_names, .{ .allowlist = &.{ "todo", "unused-decl" } }),
    );
    try std.testing.expectEqual(
        @as(?[]const u8, null),
        firstUnknown(&test_names, .{ .blocklist = &.{"empty-defer"} }),
    );
}

test "firstUnknown: finds the unknown name in an allowlist and in a blocklist" {
    try std.testing.expectEqualStrings(
        "todo-comment",
        firstUnknown(&test_names, .{ .allowlist = &.{ "todo", "todo-comment", "nope" } }).?,
    );
    try std.testing.expectEqualStrings(
        "Todo",
        firstUnknown(&test_names, .{ .blocklist = &.{"Todo"} }).?,
    );
    try std.testing.expectEqualStrings("", firstUnknown(&test_names, .{ .allowlist = &.{""} }).?);
}

fn expectClosest(expected: ?[]const u8, name: []const u8) !void {
    const actual = closestName(&test_names, name);
    if (expected) |want| {
        try std.testing.expectEqualStrings(want, actual orelse return error.TestExpectedSuggestion);
    } else {
        try std.testing.expectEqual(@as(?[]const u8, null), actual);
    }
}

test "closestName: typing errors" {
    try expectClosest("todo", "todoo");
    try expectClosest("todo", "tdo");
    try expectClosest("unused-decl", "unused_decl");
    try expectClosest("unused-parameter", "unused-paramter");
    try expectClosest("empty-defer", "empty-deferr");
}

test "closestName: a name that is the start of a known name, or starts with one" {
    try expectClosest("todo", "todo-comment");
    try expectClosest("empty-catch-engine", "empty-catch");
    try expectClosest("unused-parameter", "unused-param");
    try expectClosest("unreachable-code", "unreachable");
}

test "closestName: no suggestion for a name that is far from every known name" {
    try expectClosest(null, "no-such-rule");
    try expectClosest(null, "line-length");
    try expectClosest(null, "");
    try expectClosest(null, "to");
    const too_long: [max_suggestion_len + 1]u8 = @splat('x');
    try expectClosest(null, &too_long);
}

fn expectMessage(expected: []const u8, name: []const u8, origin: Origin) !void {
    var output: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer output.deinit();
    try writeUnknownRule(&output.writer, &.{ "todo", "unused-decl" }, name, origin);
    try std.testing.expectEqualStrings(expected, output.written());
}

test "writeUnknownRule: names the rule, its origin, the suggestion and the known rules" {
    try expectMessage(
        "Error: unknown rule 'todos' in --do; did you mean 'todo'?\nKnown rules: todo, unused-decl\n",
        "todos",
        .do_flag,
    );
    try expectMessage(
        "Error: unknown rule 'line-length' in --skip\nKnown rules: todo, unused-decl\n",
        "line-length",
        .skip_flag,
    );
    try expectMessage(
        "Error: unknown rule 'line-length' in \"enabled_rules\" of ci/zwanzig.json\nKnown rules: todo, unused-decl\n",
        "line-length",
        .{ .enabled_rules = "ci/zwanzig.json" },
    );
    try expectMessage(
        "Error: unknown rule 'unused' in \"disabled_rules\" of .zwanzig.json; did you mean 'unused-decl'?\nKnown rules: todo, unused-decl\n",
        "unused",
        .{ .disabled_rules = ".zwanzig.json" },
    );
}
