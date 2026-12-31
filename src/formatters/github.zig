//! GitHub Actions workflow commands, one for each finding, which GitHub shows as annotations.
//!
//! GitHub does not show the command line in the log, so the message repeats the location.
//! The `file` property is absolute: the runner cuts `GITHUB_WORKSPACE` off the path, so the
//! annotation names the right file also when the step has a `working-directory`. A repository
//! that is checked out into a subdirectory of the workspace keeps that subdirectory in the
//! path, and GitHub cannot place its annotations on the files.
//!
//! `col` and `endColumn` count code points, as in the SARIF output. The location in the
//! message is the one that the text output prints.

const std = @import("std");
const diagnostic_mod = @import("../diagnostic.zig");
const ParseFailure = @import("../parse_failure.zig").ParseFailure;
const ReadFailure = @import("../read_failure.zig").ReadFailure;
const SourceLines = @import("../source_lines.zig").SourceLines;
const compat = @import("../compat.zig");

const Diagnostic = diagnostic_mod.Diagnostic;
const Location = diagnostic_mod.Location;
const Severity = diagnostic_mod.Severity;
const SourceRange = diagnostic_mod.SourceRange;

/// The runner keeps this many annotations of each level for a step, and shows the message of
/// every command in the log.
const annotations_per_level = 10;

/// The titles of the annotations of a path that cannot be read and of a file that does not
/// parse.
const read_error_title = "read-error";
const parse_error_title = "parse-error";

pub const GithubFormatter = struct {
    allocator: std.mem.Allocator,
    /// The absolute directory that relative file paths start from.
    working_dir: []const u8,
    /// The analyzed files.
    lines: *SourceLines,
    /// The paths that cannot be read.
    read_failures: []const ReadFailure = &.{},

    /// Writes nothing when there is no finding and every file is read and parses. The paths
    /// that cannot be read and the files that do not parse come first, so that they are among
    /// the errors that GitHub annotates. When there are more findings than annotations, the
    /// output ends with a count of the rest by rule.
    pub fn write(
        self: GithubFormatter,
        writer: *std.Io.Writer,
        diagnostics: []const Diagnostic,
        parse_failures: []const ParseFailure,
    ) !void {
        for (self.read_failures) |failure| try self.writeReadFailure(writer, failure);
        for (parse_failures) |failure| try self.writeParseFailure(writer, failure);
        for (diagnostics) |diagnostic| try self.writeDiagnostic(writer, diagnostic);
        try self.writeSummary(writer, diagnostics, parse_failures.len);
    }

    /// The findings of one level and rule that got no annotation.
    const Omitted = struct {
        severity: Severity,
        rule_id: []const u8,
        count: usize,

        /// Errors first, then by the name of the rule.
        fn lessThan(_: void, a: Omitted, b: Omitted) bool {
            if (a.severity != b.severity) return @intFromEnum(a.severity) > @intFromEnum(b.severity);
            return std.mem.lessThan(u8, a.rule_id, b.rule_id);
        }
    };

    fn writeSummary(
        self: GithubFormatter,
        writer: *std.Io.Writer,
        diagnostics: []const Diagnostic,
        parse_failure_count: usize,
    ) !void {
        var written = std.EnumArray(Severity, usize).initFill(0);
        var omitted: std.ArrayList(Omitted) = .empty;
        defer omitted.deinit(self.allocator);

        // The failures are errors, in the order in which `write` puts them out.
        const failures = [_]struct { title: []const u8, count: usize }{
            .{ .title = read_error_title, .count = self.read_failures.len },
            .{ .title = parse_error_title, .count = parse_failure_count },
        };
        for (failures) |failure| {
            const errors = written.getPtr(.err);
            const annotated = @min(failure.count, annotations_per_level -| errors.*);
            errors.* += failure.count;
            if (failure.count > annotated) {
                try omitted.append(self.allocator, .{ .severity = .err, .rule_id = failure.title, .count = failure.count - annotated });
            }
        }

        for (diagnostics) |diagnostic| {
            const count = written.getPtr(diagnostic.severity);
            count.* += 1;
            if (count.* <= annotations_per_level) continue;
            for (omitted.items) |*entry| {
                if (entry.severity == diagnostic.severity and std.mem.eql(u8, entry.rule_id, diagnostic.rule_id)) {
                    entry.count += 1;
                    break;
                }
            } else try omitted.append(self.allocator, .{ .severity = diagnostic.severity, .rule_id = diagnostic.rule_id, .count = 1 });
        }
        if (omitted.items.len == 0) return;

        std.mem.sort(Omitted, omitted.items, {}, Omitted.lessThan);
        try writer.print(
            "GitHub annotates the first {d} errors, warnings and notices of a step. The log above has every finding. Without an annotation:\n",
            .{annotations_per_level},
        );
        for (omitted.items) |entry| {
            try writer.print("  {d} {s}(s) of {s}\n", .{ entry.count, command(entry.severity), entry.rule_id });
        }
    }

    fn writeDiagnostic(self: GithubFormatter, writer: *std.Io.Writer, diagnostic: Diagnostic) !void {
        const range = diagnostic.range;
        const columns = try self.lines.inCodePoints(diagnostic.file_path, range);
        try self.writeProperties(writer, command(diagnostic.severity), diagnostic.file_path, range.start);
        // The runner drops the columns of a range that spans several lines.
        if (range.end.line != range.start.line) {
            try writer.print(",endLine={d}", .{range.end.line});
        } else {
            try writer.print(",col={d}", .{columns.start.column});
            // A finding about a position has no end column.
            if (columns.end.column > columns.start.column) try writer.print(",endColumn={d}", .{columns.end.column});
        }
        try writer.writeAll(",title=");
        try writeEscaped(writer, diagnostic.rule_id, .property);
        try writer.writeAll("::");
        try writeMessageStart(writer, diagnostic.file_path, range.start);
        try writer.print("[{s}] ", .{diagnostic.rule_id});
        try writeEscaped(writer, diagnostic.message, .data);
        if (diagnostic.related_range) |related| {
            try writer.print(" (related: {d}:{d})", .{ related.start.line, related.start.column });
        }
        try writer.writeByte('\n');
    }

    fn writeParseFailure(self: GithubFormatter, writer: *std.Io.Writer, failure: ParseFailure) !void {
        const start = Location.init(failure.line, failure.column);
        try self.writeProperties(writer, command(.err), failure.file_path, start);
        const columns = try self.lines.inCodePoints(failure.file_path, SourceRange.fromSingleLocation(start));
        try writer.print(",col={d},title={s}::", .{ columns.start.column, parse_error_title });
        try writeMessageStart(writer, failure.file_path, start);
        try writeEscaped(writer, failure.message, .data);
        try writer.writeByte('\n');
    }

    /// Nothing of the path was read, so the annotation has no line.
    fn writeReadFailure(self: GithubFormatter, writer: *std.Io.Writer, failure: ReadFailure) !void {
        try self.writeFile(writer, command(.err), failure.path);
        try writer.print(",title={s}::", .{read_error_title});
        try writeEscaped(writer, failure.path, .data);
        try writer.writeAll(": cannot read the file: ");
        try writeEscaped(writer, failure.message(), .data);
        try writer.writeByte('\n');
    }

    fn writeProperties(
        self: GithubFormatter,
        writer: *std.Io.Writer,
        name: []const u8,
        file_path: []const u8,
        start: Location,
    ) !void {
        try self.writeFile(writer, name, file_path);
        try writer.print(",line={d}", .{start.line});
    }

    /// Writes the command up to and including its `file` property.
    fn writeFile(self: GithubFormatter, writer: *std.Io.Writer, name: []const u8, file_path: []const u8) !void {
        const absolute_path = try std.fs.path.resolve(self.allocator, &.{ self.working_dir, file_path });
        defer self.allocator.free(absolute_path);

        try writer.print("::{s} file=", .{name});
        try writeEscaped(writer, absolute_path, .property);
    }

    fn writeMessageStart(writer: *std.Io.Writer, file_path: []const u8, start: Location) std.Io.Writer.Error!void {
        try writeEscaped(writer, file_path, .data);
        try writer.print(":{d}:{d}: ", .{ start.line, start.column });
    }

    fn command(severity: Severity) []const u8 {
        return switch (severity) {
            .hint => "notice",
            .warning => "warning",
            .err => "error",
        };
    }

    const Part = enum { property, data };

    /// A property ends at `,` or `::`, and the command ends at the end of the line. The runner
    /// decodes `%XX` in both parts.
    fn writeEscaped(writer: *std.Io.Writer, text: []const u8, part: Part) std.Io.Writer.Error!void {
        for (text) |byte| {
            const needs_escape = switch (byte) {
                '%', '\r', '\n' => true,
                ':', ',' => part == .property,
                else => false,
            };
            if (needs_escape) {
                try writer.print("%{X:0>2}", .{byte});
            } else {
                try writer.writeByte(byte);
            }
        }
    }
};

fn expectOutput(diagnostics: []const Diagnostic, parse_failures: []const ParseFailure, expected: []const u8) !void {
    var lines = SourceLines.init(std.testing.allocator, compat.defaultContext());
    defer lines.deinit();
    // Lines that are long and ASCII, so that a column stays what the test gave.
    for ([_][]const u8{ "a.zig", "./dir/a,b:c%.zig", "/elsewhere/broken.zig" }) |path| {
        const long = "xxxxxxxxxxxxxxxxxxxx\n";
        try lines.add(path, long ++ long ++ long ++ long ++ long ++ long ++ long ++ long);
    }
    try expectOutputWith(&lines, diagnostics, parse_failures, expected);
}

fn expectOutputWith(
    lines: *SourceLines,
    diagnostics: []const Diagnostic,
    parse_failures: []const ParseFailure,
    expected: []const u8,
) !void {
    var output: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer output.deinit();
    const formatter: GithubFormatter = .{ .allocator = std.testing.allocator, .working_dir = "/work/repo", .lines = lines };
    try formatter.write(&output.writer, diagnostics, parse_failures);
    try std.testing.expectEqualStrings(expected, output.written());
}

fn testDiagnostic(severity: Severity, path: []const u8, message: []const u8, range: SourceRange) Diagnostic {
    return .{ .file_path = path, .rule_id = "demo-rule", .severity = severity, .message = message, .range = range };
}

test "GitHub output: severities map to the three annotation commands" {
    const point = SourceRange.fromSingleLocation(Location.init(3, 7));
    try expectOutput(&.{
        testDiagnostic(.err, "a.zig", "first", point),
        testDiagnostic(.warning, "a.zig", "second", point),
        testDiagnostic(.hint, "a.zig", "third", point),
    }, &.{},
        \\::error file=/work/repo/a.zig,line=3,col=7,title=demo-rule::a.zig:3:7: [demo-rule] first
        \\::warning file=/work/repo/a.zig,line=3,col=7,title=demo-rule::a.zig:3:7: [demo-rule] second
        \\::notice file=/work/repo/a.zig,line=3,col=7,title=demo-rule::a.zig:3:7: [demo-rule] third
        \\
    );
}

test "GitHub output: a range keeps its columns only within one line" {
    try expectOutput(&.{
        testDiagnostic(.warning, "a.zig", "name", SourceRange.init(Location.init(1, 4), Location.init(1, 9))),
        testDiagnostic(.warning, "a.zig", "block", SourceRange.init(Location.init(2, 4), Location.init(5, 1))),
    }, &.{},
        \\::warning file=/work/repo/a.zig,line=1,col=4,endColumn=9,title=demo-rule::a.zig:1:4: [demo-rule] name
        \\::warning file=/work/repo/a.zig,line=2,endLine=5,title=demo-rule::a.zig:2:4: [demo-rule] block
        \\
    );
}

test "GitHub output: special characters cannot end a property or the command" {
    var diagnostic = testDiagnostic(.err, "./dir/a,b:c%.zig", "100%: a, b\r\n::error::x", SourceRange.fromSingleLocation(Location.init(1, 1)));
    diagnostic.related_range = SourceRange.fromSingleLocation(Location.init(8, 2));
    try expectOutput(&.{diagnostic}, &.{},
        \\::error file=/work/repo/dir/a%2Cb%3Ac%25.zig,line=1,col=1,title=demo-rule::./dir/a,b:c%25.zig:1:1: [demo-rule] 100%25: a, b%0D%0A::error::x (related: 8:2)
        \\
    );
}

test "GitHub output: an absolute path stays, and a parse failure is an error annotation" {
    var path = "/elsewhere/broken.zig".*;
    var message = "expected expression".*;
    try expectOutput(&.{}, &.{.{ .file_path = &path, .line = 2, .column = 11, .message = &message }},
        \\::error file=/elsewhere/broken.zig,line=2,col=11,title=parse-error::/elsewhere/broken.zig:2:11: expected expression
        \\
    );
}

test "GitHub output: a clean run writes nothing" {
    try expectOutput(&.{}, &.{}, "");
}

test "GitHub output: columns count code points, and the message keeps bytes" {
    var lines = SourceLines.init(std.testing.allocator, compat.defaultContext());
    defer lines.deinit();
    // `x` is byte column 8 and code point column 7, because `é` is two bytes.
    try lines.add("a.zig", "\t\"é\"; x\n");
    const range = SourceRange.init(Location.init(1, 8), Location.init(1, 9));
    try expectOutputWith(&lines, &.{testDiagnostic(.warning, "a.zig", "m", range)}, &.{},
        \\::warning file=/work/repo/a.zig,line=1,col=7,endColumn=8,title=demo-rule::a.zig:1:8: [demo-rule] m
        \\
    );
}

test "GitHub output: the findings without an annotation are counted by level and rule" {
    const point = SourceRange.fromSingleLocation(Location.init(1, 1));
    var diagnostics: [2 * annotations_per_level + 5]Diagnostic = undefined;
    for (&diagnostics, 0..) |*diagnostic, i| {
        diagnostic.* = testDiagnostic(if (i < annotations_per_level + 2) .warning else .err, "a.zig", "m", point);
        if (i == annotations_per_level) diagnostic.rule_id = "other-rule";
    }
    var path = "/elsewhere/broken.zig".*;
    var message = "expected expression".*;

    var lines = SourceLines.init(std.testing.allocator, compat.defaultContext());
    defer lines.deinit();
    try lines.add("a.zig", "x\n");
    try lines.add(&path, "x\n\n");
    var output: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer output.deinit();
    const formatter: GithubFormatter = .{ .allocator = std.testing.allocator, .working_dir = "/work/repo", .lines = &lines };
    try formatter.write(&output.writer, &diagnostics, &.{.{ .file_path = &path, .line = 1, .column = 1, .message = &message }});

    // The parse failure is the first command, and it takes one of the error annotations.
    try std.testing.expectStringStartsWith(output.written(), "::error file=/elsewhere/broken.zig");
    try std.testing.expectStringEndsWith(output.written(),
        \\GitHub annotates the first 10 errors, warnings and notices of a step. The log above has every finding. Without an annotation:
        \\  4 error(s) of demo-rule
        \\  1 warning(s) of demo-rule
        \\  1 warning(s) of other-rule
        \\
    );
}

test "GitHub output: the columns of a parse failure count code points" {
    var path = "a.zig".*;
    var message = "expected expression".*;
    var lines = SourceLines.init(std.testing.allocator, compat.defaultContext());
    defer lines.deinit();
    try lines.add("a.zig", "\"é\" x\n");
    try expectOutputWith(&lines, &.{}, &.{.{ .file_path = &path, .line = 1, .column = 6, .message = &message }},
        \\::error file=/work/repo/a.zig,line=1,col=5,title=parse-error::a.zig:1:6: expected expression
        \\
    );
}

test "GitHub output: files that do not parse beyond the annotations are counted" {
    var path = "a.zig".*;
    var message = "expected expression".*;
    var many: [annotations_per_level + 2]ParseFailure = undefined;
    for (&many) |*failure| failure.* = .{ .file_path = &path, .line = 1, .column = 1, .message = &message };

    var lines = SourceLines.init(std.testing.allocator, compat.defaultContext());
    defer lines.deinit();
    try lines.add("a.zig", "x\n");
    var output: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer output.deinit();
    const formatter: GithubFormatter = .{ .allocator = std.testing.allocator, .working_dir = "/work/repo", .lines = &lines };
    try formatter.write(&output.writer, &.{}, &many);

    try std.testing.expectStringEndsWith(output.written(),
        \\Without an annotation:
        \\  2 error(s) of parse-error
        \\
    );
}

test "GitHub output: a path that cannot be read is an error annotation without a line" {
    var path = "dir/gone.zig".*;
    var lines = SourceLines.init(std.testing.allocator, compat.defaultContext());
    defer lines.deinit();
    var output: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer output.deinit();
    const formatter: GithubFormatter = .{
        .allocator = std.testing.allocator,
        .working_dir = "/work/repo",
        .lines = &lines,
        .read_failures = &.{.{ .path = &path, .cause = error.FileNotFound }},
    };
    try formatter.write(&output.writer, &.{}, &.{});

    try std.testing.expectEqualStrings(
        \\::error file=/work/repo/dir/gone.zig,title=read-error::dir/gone.zig: cannot read the file: no such file or directory
        \\
    , output.written());
}

test "GitHub output: read and parse failures share the error annotations" {
    var path = "a.zig".*;
    var message = "expected expression".*;
    var reads: [annotations_per_level - 1]ReadFailure = undefined;
    for (&reads) |*failure| failure.* = .{ .path = &path, .cause = error.FileNotFound };
    var parses: [3]ParseFailure = undefined;
    for (&parses) |*failure| failure.* = .{ .file_path = &path, .line = 1, .column = 1, .message = &message };

    var lines = SourceLines.init(std.testing.allocator, compat.defaultContext());
    defer lines.deinit();
    try lines.add("a.zig", "x\n");
    var output: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer output.deinit();
    const formatter: GithubFormatter = .{ .allocator = std.testing.allocator, .working_dir = "/work/repo", .lines = &lines, .read_failures = &reads };
    const point = SourceRange.fromSingleLocation(Location.init(1, 1));
    try formatter.write(&output.writer, &.{testDiagnostic(.err, "a.zig", "m", point)}, &parses);

    try std.testing.expectStringStartsWith(output.written(), "::error file=/work/repo/a.zig,title=read-error::");
    try std.testing.expectStringEndsWith(output.written(),
        \\Without an annotation:
        \\  1 error(s) of demo-rule
        \\  2 error(s) of parse-error
        \\
    );
}
