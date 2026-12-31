const std = @import("std");
const CheckerManagerWithRules = @import("../checker.zig").CheckerManagerWithRules;
const diagnostic_mod = @import("../diagnostic.zig");
const Diagnostic = diagnostic_mod.Diagnostic;
const Location = diagnostic_mod.Location;
const SourceRange = diagnostic_mod.SourceRange;
const ParseFailure = @import("../parse_failure.zig").ParseFailure;
const ReadFailure = @import("../read_failure.zig").ReadFailure;
const SourceLines = @import("../source_lines.zig").SourceLines;
const compat = @import("../compat.zig");

pub const SarifFormatter = struct {
    allocator: std.mem.Allocator,
    checker_manager: *const CheckerManagerWithRules,
    tool_version: []const u8,
    diagnostics: []const Diagnostic,
    /// The analyzed files. SARIF has no byte columns, so the columns are converted.
    lines: *SourceLines,
    /// Files that do not parse. They fail the run, so the run reports an unsuccessful invocation.
    parse_failures: []const ParseFailure = &.{},
    /// Files and directories that could not be read. They fail the run as well.
    read_failures: []const ReadFailure = &.{},

    pub fn init(
        allocator: std.mem.Allocator,
        checker_manager: *const CheckerManagerWithRules,
        tool_version: []const u8,
        diagnostics: []const Diagnostic,
        lines: *SourceLines,
    ) SarifFormatter {
        return .{
            .allocator = allocator,
            .checker_manager = checker_manager,
            .tool_version = tool_version,
            .diagnostics = diagnostics,
            .lines = lines,
        };
    }

    pub fn write(self: *SarifFormatter, output_writer: anytype) !void {
        var alloc_writer: std.Io.Writer.Allocating = .init(self.allocator);
        defer alloc_writer.deinit();

        var jw: std.json.Stringify = .{
            .writer = &alloc_writer.writer,
            .options = .{ .whitespace = .indent_2 },
        };

        try jw.beginObject();

        try jw.objectField("version");
        try jw.write("2.1.0");

        try jw.objectField("$schema");
        try jw.write("https://raw.githubusercontent.com/oasis-tcs/sarif-spec/master/Schemata/sarif-schema-2.1.0.json");

        try jw.objectField("runs");
        try jw.beginArray();
        try jw.beginObject();

        try jw.objectField("columnKind");
        try jw.write("unicodeCodePoints");

        // Tool section
        try jw.objectField("tool");
        try jw.beginObject();
        try jw.objectField("driver");
        try jw.beginObject();

        try jw.objectField("name");
        try jw.write("Zwanzig");

        try jw.objectField("informationUri");
        try jw.write("https://github.com/forketyfork/zwanzig");

        try jw.objectField("version");
        try jw.write(self.tool_version);

        // Rules array
        try jw.objectField("rules");
        try jw.beginArray();

        for (self.checker_manager.checkers.items) |checker| {
            try jw.beginObject();
            try jw.objectField("id");
            try jw.write(checker.name);
            try jw.objectField("shortDescription");
            try jw.beginObject();
            try jw.objectField("text");
            try jw.write(checker.name);
            try jw.endObject();
            try jw.objectField("defaultConfiguration");
            try jw.beginObject();
            try jw.objectField("level");
            try jw.write(checker.default_severity.toSarifLevel());
            try jw.endObject();
            try jw.endObject();
        }

        for (self.checker_manager.adapted_rules.items) |rule| {
            try jw.beginObject();
            try jw.objectField("id");
            try jw.write(rule.name);
            try jw.objectField("shortDescription");
            try jw.beginObject();
            try jw.objectField("text");
            try jw.write(rule.name);
            try jw.endObject();
            try jw.endObject();
        }

        try jw.endArray(); // rules
        try jw.endObject(); // driver
        try jw.endObject(); // tool

        // Results array
        try jw.objectField("results");
        try jw.beginArray();

        for (self.diagnostics) |diag| {
            var converted = diag;
            converted.range = try self.lines.inCodePoints(diag.file_path, diag.range);
            if (diag.related_range) |related| {
                converted.related_range = try self.lines.inCodePoints(diag.file_path, related);
            }
            try converted.writeSarifJson(&jw);
        }

        try jw.endArray(); // results

        if (self.parse_failures.len > 0 or self.read_failures.len > 0) {
            try jw.objectField("invocations");
            try jw.beginArray();
            try jw.beginObject();
            try jw.objectField("executionSuccessful");
            try jw.write(false);
            try jw.objectField("toolExecutionNotifications");
            try jw.beginArray();
            for (self.parse_failures) |failure| {
                const at = SourceRange.fromSingleLocation(Location.init(failure.line, failure.column));
                var converted = failure;
                converted.column = (try self.lines.inCodePoints(failure.file_path, at)).start.column;
                try converted.writeSarifNotification(&jw);
            }
            for (self.read_failures) |failure| {
                try failure.writeSarifNotification(&jw);
            }
            try jw.endArray();
            try jw.endObject();
            try jw.endArray();
        }

        try jw.endObject(); // run
        try jw.endArray(); // runs
        try jw.endObject(); // root

        try output_writer.writeAll(alloc_writer.written());
        try output_writer.writeByte('\n');
    }
};

test "SarifFormatter produces valid JSON" {
    const testing = std.testing;
    const allocator = testing.allocator;

    var manager = CheckerManagerWithRules.init(allocator);
    defer manager.deinit();
    var lines = SourceLines.init(allocator, compat.defaultContext());
    defer lines.deinit();

    var diag = try Diagnostic.init(
        allocator,
        "test.zig",
        "test-rule",
        .err,
        "Test message",
        SourceRange.init(Location.init(1, 1), Location.init(1, 10)),
    );
    defer diag.deinit(allocator);

    const diagnostics = [_]Diagnostic{diag};

    var formatter = SarifFormatter.init(allocator, &manager, "1.0.0", &diagnostics, &lines);
    try lines.add("test.zig", "const demo = 1;\n");

    var output: std.Io.Writer.Allocating = .init(allocator);
    defer output.deinit();

    try formatter.write(&output.writer);

    const result = output.written();
    try testing.expect(std.mem.indexOf(u8, result, "\"version\": \"2.1.0\"") != null);
    try testing.expect(std.mem.indexOf(u8, result, "\"name\": \"Zwanzig\"") != null);
    try testing.expect(std.mem.indexOf(u8, result, "\"results\":") != null);
    try testing.expect(std.mem.indexOf(u8, result, "\"ruleId\": \"test-rule\"") != null);
}

test "SarifFormatter escapes special characters" {
    const testing = std.testing;
    const allocator = testing.allocator;

    var manager = CheckerManagerWithRules.init(allocator);
    defer manager.deinit();
    var lines = SourceLines.init(allocator, compat.defaultContext());
    defer lines.deinit();

    var diag = try Diagnostic.init(
        allocator,
        "test.zig",
        "test-rule",
        .warning,
        "Message with \"quotes\" and\nnewline",
        SourceRange.init(Location.init(1, 1), Location.init(1, 1)),
    );
    defer diag.deinit(allocator);

    const diagnostics = [_]Diagnostic{diag};

    var formatter = SarifFormatter.init(allocator, &manager, "1.0.0", &diagnostics, &lines);
    try lines.add("test.zig", "const demo = 1;\n");

    var output: std.Io.Writer.Allocating = .init(allocator);
    defer output.deinit();

    try formatter.write(&output.writer);

    const result = output.written();
    // Check that quotes and newlines are properly escaped
    try testing.expect(std.mem.indexOf(u8, result, "\\\"quotes\\\"") != null);
    try testing.expect(std.mem.indexOf(u8, result, "\\n") != null);
}

fn member(value: std.json.Value, name: []const u8) !std.json.Value {
    return value.object.get(name) orelse error.TestUnexpectedResult;
}

test "SarifFormatter reports a file that does not parse as an unsuccessful invocation" {
    const testing = std.testing;
    const allocator = testing.allocator;

    var manager = CheckerManagerWithRules.init(allocator);
    defer manager.deinit();
    var lines = SourceLines.init(allocator, compat.defaultContext());
    defer lines.deinit();

    var failure: ParseFailure = .{
        .file_path = try allocator.dupe(u8, "src/broken#1.zig"),
        .line = 3,
        .column = 7,
        .message = try allocator.dupe(u8, "expected expression, found ';'"),
    };
    defer failure.deinit(allocator);
    try lines.add("src/broken#1.zig", "a\nb\né = ;\n");

    var formatter = SarifFormatter.init(allocator, &manager, "1.0.0", &.{}, &lines);
    formatter.parse_failures = &.{failure};

    var output: std.Io.Writer.Allocating = .init(allocator);
    defer output.deinit();
    try formatter.write(&output.writer);

    const parsed = try std.json.parseFromSlice(std.json.Value, allocator, output.written(), .{});
    defer parsed.deinit();
    const run = (try member(parsed.value, "runs")).array.items[0];
    const invocation = (try member(run, "invocations")).array.items[0];
    try testing.expect(!(try member(invocation, "executionSuccessful")).bool);
    const notification = (try member(invocation, "toolExecutionNotifications")).array.items[0];
    try testing.expectEqualStrings("error", (try member(notification, "level")).string);
    const location = try member((try member(notification, "locations")).array.items[0], "physicalLocation");
    try testing.expectEqualStrings("src/broken%231.zig", (try member(try member(location, "artifactLocation"), "uri")).string);
    try testing.expectEqual(@as(i64, 3), (try member(try member(location, "region"), "startLine")).integer);
    // Byte column 7 of `é = ;` is code point column 6.
    try testing.expectEqual(@as(i64, 6), (try member(try member(location, "region"), "startColumn")).integer);
}

test "SarifFormatter has no invocations when every file parses" {
    const testing = std.testing;
    const allocator = testing.allocator;

    var manager = CheckerManagerWithRules.init(allocator);
    defer manager.deinit();
    var lines = SourceLines.init(allocator, compat.defaultContext());
    defer lines.deinit();

    var formatter = SarifFormatter.init(allocator, &manager, "1.0.0", &.{}, &lines);
    var output: std.Io.Writer.Allocating = .init(allocator);
    defer output.deinit();
    try formatter.write(&output.writer);

    try testing.expect(std.mem.indexOf(u8, output.written(), "invocations") == null);
}

test "SarifFormatter reports a file that cannot be read as an unsuccessful invocation" {
    const allocator = std.testing.allocator;
    var manager = CheckerManagerWithRules.init(allocator);
    defer manager.deinit();

    const path = try allocator.dupe(u8, "src/closed.zig");
    defer allocator.free(path);
    var lines = SourceLines.init(allocator, compat.defaultContext());
    defer lines.deinit();
    var formatter = SarifFormatter.init(allocator, &manager, "1.0.0", &.{}, &lines);
    formatter.read_failures = &.{.{ .path = path, .cause = error.AccessDenied }};

    var output: std.Io.Writer.Allocating = .init(allocator);
    defer output.deinit();
    try formatter.write(&output.writer);

    const parsed = try std.json.parseFromSlice(std.json.Value, allocator, output.written(), .{});
    defer parsed.deinit();
    const run = (try member(parsed.value, "runs")).array.items[0];
    const invocation = (try member(run, "invocations")).array.items[0];
    try std.testing.expect(!(try member(invocation, "executionSuccessful")).bool);
    const notification = (try member(invocation, "toolExecutionNotifications")).array.items[0];
    try std.testing.expectEqualStrings("cannot read the file: access denied", (try member(try member(notification, "message"), "text")).string);
    const location = try member((try member(notification, "locations")).array.items[0], "physicalLocation");
    try std.testing.expectEqualStrings("src/closed.zig", (try member(try member(location, "artifactLocation"), "uri")).string);
}

test "SarifFormatter counts columns in code points and says so" {
    const testing = std.testing;
    const allocator = testing.allocator;

    var manager = CheckerManagerWithRules.init(allocator);
    defer manager.deinit();
    var lines = SourceLines.init(allocator, compat.defaultContext());
    defer lines.deinit();
    // `é` is two bytes, so `x` is byte column 9 and code point column 8.
    try lines.add("a.zig", "\t\"é\"; x\n");

    const diagnostics = [_]Diagnostic{.{
        .file_path = "a.zig",
        .rule_id = "test-rule",
        .severity = .warning,
        .message = "m",
        .range = SourceRange.init(Location.init(1, 8), Location.init(1, 9)),
        .related_range = SourceRange.init(Location.init(1, 8), Location.init(1, 9)),
    }};
    var formatter = SarifFormatter.init(allocator, &manager, "1.0.0", &diagnostics, &lines);

    var output: std.Io.Writer.Allocating = .init(allocator);
    defer output.deinit();
    try formatter.write(&output.writer);

    const parsed = try std.json.parseFromSlice(std.json.Value, allocator, output.written(), .{});
    defer parsed.deinit();
    const run = (try member(parsed.value, "runs")).array.items[0];
    try testing.expectEqualStrings("unicodeCodePoints", (try member(run, "columnKind")).string);
    const result = (try member(run, "results")).array.items[0];
    for ([_][]const u8{ "locations", "relatedLocations" }) |key| {
        const location = try member((try member(result, key)).array.items[0], "physicalLocation");
        const region = try member(location, "region");
        try testing.expectEqual(@as(i64, 7), (try member(region, "startColumn")).integer);
        try testing.expectEqual(@as(i64, 8), (try member(region, "endColumn")).integer);
    }
}
