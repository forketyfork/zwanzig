//! GitHub Actions workflow commands, one for each finding, which GitHub shows as annotations.
//!
//! GitHub does not show the command line in the log, so the message repeats the location.
//! The `file` property is absolute: the runner cuts `GITHUB_WORKSPACE` off the path, so the
//! annotation names the right file also when the step has a `working-directory`. A repository
//! that is checked out into a subdirectory of the workspace keeps that subdirectory in the
//! path, and GitHub cannot place its annotations on the files.

const std = @import("std");
const diagnostic_mod = @import("../diagnostic.zig");
const ParseFailure = @import("../parse_failure.zig").ParseFailure;

const Diagnostic = diagnostic_mod.Diagnostic;
const Location = diagnostic_mod.Location;
const Severity = diagnostic_mod.Severity;
const SourceRange = diagnostic_mod.SourceRange;

pub const GithubFormatter = struct {
    allocator: std.mem.Allocator,
    /// The absolute directory that relative file paths start from.
    working_dir: []const u8,

    pub const Error = std.mem.Allocator.Error || std.Io.Writer.Error;

    /// Writes nothing when there is no finding and every file parses.
    pub fn write(
        self: GithubFormatter,
        writer: *std.Io.Writer,
        diagnostics: []const Diagnostic,
        parse_failures: []const ParseFailure,
    ) Error!void {
        for (diagnostics) |diagnostic| try self.writeDiagnostic(writer, diagnostic);
        for (parse_failures) |failure| try self.writeParseFailure(writer, failure);
    }

    fn writeDiagnostic(self: GithubFormatter, writer: *std.Io.Writer, diagnostic: Diagnostic) Error!void {
        const range = diagnostic.range;
        try self.writeProperties(writer, command(diagnostic.severity), diagnostic.file_path, range.start);
        // The runner drops the columns of a range that spans several lines.
        if (range.end.line != range.start.line) {
            try writer.print(",endLine={d}", .{range.end.line});
        } else {
            try writer.print(",col={d}", .{range.start.column});
            if (range.end.column > range.start.column) try writer.print(",endColumn={d}", .{range.end.column});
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

    fn writeParseFailure(self: GithubFormatter, writer: *std.Io.Writer, failure: ParseFailure) Error!void {
        const start = Location.init(failure.line, failure.column);
        try self.writeProperties(writer, command(.err), failure.file_path, start);
        try writer.print(",col={d},title=parse-error::", .{start.column});
        try writeMessageStart(writer, failure.file_path, start);
        try writeEscaped(writer, failure.message, .data);
        try writer.writeByte('\n');
    }

    fn writeProperties(
        self: GithubFormatter,
        writer: *std.Io.Writer,
        name: []const u8,
        file_path: []const u8,
        start: Location,
    ) Error!void {
        const absolute_path = try std.fs.path.resolve(self.allocator, &.{ self.working_dir, file_path });
        defer self.allocator.free(absolute_path);

        try writer.print("::{s} file=", .{name});
        try writeEscaped(writer, absolute_path, .property);
        try writer.print(",line={d}", .{start.line});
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
    var output: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer output.deinit();
    const formatter: GithubFormatter = .{ .allocator = std.testing.allocator, .working_dir = "/work/repo" };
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
