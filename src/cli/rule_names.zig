//! Validation of the rule names that the user gives on the command line and in the config
//! file. A name that zwanzig does not know would otherwise select nothing, and a run with
//! `--do` and a mistyped name would look like a clean result.

const std = @import("std");
const RuleFilter = @import("../rule_filter.zig").RuleFilter;
const name_suggestion = @import("../name_suggestion.zig");
const renamed_rules = @import("../renamed_rules.zig");
const config = @import("../config.zig");

/// Where a rule name comes from, for the error message.
pub const Origin = union(enum) {
    do_flag,
    skip_flag,
    /// The payload is the path of the config file.
    enabled_rules: []const u8,
    disabled_rules: []const u8,
    rules: []const u8,
};

/// The only place that decides whether a name selects a rule, on the command line, in the
/// config file and in a suppression comment. The old name of a rule
/// that another rule replaced is accepted too; see `renamed_rules.zig`.
pub fn isKnown(known: []const []const u8, name: []const u8) bool {
    const current = renamed_rules.currentName(name);
    for (known) |known_name| {
        if (std.mem.eql(u8, known_name, current)) return true;
    }
    return false;
}

/// Returns the first name that is not the current name of a rule. "rules" of the config file
/// takes no old names.
pub fn firstNotCurrent(known: []const []const u8, settings: []const config.RuleSettings) ?[]const u8 {
    for (settings) |entry| {
        for (known) |known_name| {
            if (std.mem.eql(u8, known_name, entry.rule)) break;
        } else return entry.rule;
    }
    return null;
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

pub fn writeUnknownRule(
    writer: *std.Io.Writer,
    known: []const []const u8,
    name: []const u8,
    origin: Origin,
) std.Io.Writer.Error!void {
    try writer.print("Error: unknown rule '{s}' in ", .{name});
    try writeOrigin(writer, origin);
    if (renamed_rules.replacement(name) orelse name_suggestion.closest(known, name)) |suggestion| {
        try writer.print("; did you mean '{s}'?", .{suggestion});
    }
    try writer.writeAll("\nKnown rules: ");
    for (known, 0..) |known_name, i| {
        if (i > 0) try writer.writeAll(", ");
        try writer.writeAll(known_name);
    }
    try writer.writeAll("\n");
}

/// Writes a warning for each name of the filter that is the old name of a rule, and returns
/// how many there are.
pub fn warnOnRenamed(writer: *std.Io.Writer, filter: RuleFilter, origin: Origin) std.Io.Writer.Error!usize {
    const names, const effect = switch (filter) {
        .none => return 0,
        .allowlist => |list| .{ list, "it selects" },
        .blocklist => |list| .{ list, "to turn its reports off, name" },
    };
    var count: usize = 0;
    for (names) |name| {
        const current = renamed_rules.replacement(name) orelse continue;
        try writer.print("warning: rule '{s}' in ", .{name});
        try writeOrigin(writer, origin);
        try writer.print(" is now part of '{s}'; {s} '{s}'. The next release does not accept the old name.\n", .{ current, effect, current });
        count += 1;
    }
    return count;
}

fn writeOrigin(writer: *std.Io.Writer, origin: Origin) std.Io.Writer.Error!void {
    switch (origin) {
        .do_flag => try writer.writeAll("--do"),
        .skip_flag => try writer.writeAll("--skip"),
        .enabled_rules => |config_path| try writer.print("\"enabled_rules\" of {s}", .{config_path}),
        .disabled_rules => |config_path| try writer.print("\"disabled_rules\" of {s}", .{config_path}),
        .rules => |config_path| try writer.print("\"rules\" of {s}", .{config_path}),
    }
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

test "warnOnRenamed: says what the old name does" {
    var output: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer output.deinit();
    try std.testing.expectEqual(1, try warnOnRenamed(&output.writer, .{ .allowlist = &.{ "todo", "return-local-ptr" } }, .do_flag));
    try std.testing.expectEqual(1, try warnOnRenamed(&output.writer, .{ .blocklist = &.{"return-local-ptr"} }, .{ .disabled_rules = "z.json" }));
    try std.testing.expectEqual(0, try warnOnRenamed(&output.writer, .{ .allowlist = &.{"todo"} }, .do_flag));
    try std.testing.expectEqualStrings(
        "warning: rule 'return-local-ptr' in --do is now part of 'stack-escape-engine'; it selects 'stack-escape-engine'. The next release does not accept the old name.\n" ++
            "warning: rule 'return-local-ptr' in \"disabled_rules\" of z.json is now part of 'stack-escape-engine'; to turn its reports off, name 'stack-escape-engine'. The next release does not accept the old name.\n",
        output.written(),
    );
}

test "firstNotCurrent: \"rules\" takes only current names, and suggests them for old ones" {
    const known = [_][]const u8{ "stack-escape-engine", "todo" };
    try std.testing.expect(firstNotCurrent(&known, &.{.{ .rule = "todo" }}) == null);
    try std.testing.expectEqualStrings("return-local-ptr", firstNotCurrent(&known, &.{ .{ .rule = "todo" }, .{ .rule = "return-local-ptr" } }).?);

    var output: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer output.deinit();
    try writeUnknownRule(&output.writer, &known, "return-local-ptr", .{ .rules = "z.json" });
    try std.testing.expectStringStartsWith(output.written(), "Error: unknown rule 'return-local-ptr' in \"rules\" of z.json; did you mean 'stack-escape-engine'?\n");
}
