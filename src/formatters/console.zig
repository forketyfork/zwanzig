const std = @import("std");
const compat = @import("../compat.zig");
const Diagnostic = @import("../rule.zig").Diagnostic;
const diagnostic_mod = @import("../diagnostic.zig");
const source_lines = @import("../source_lines.zig");

const Location = diagnostic_mod.Location;
const SourceRange = diagnostic_mod.SourceRange;
const SourceLines = source_lines.SourceLines;

pub const ConsoleFormatter = struct {
    lines: *SourceLines,
    /// Files that do not parse. A clean run must not claim that they have no issues.
    unparsed_file_count: usize = 0,
    /// Files and directories that could not be read, for the same reason.
    unread_path_count: usize = 0,

    pub fn init(lines: *SourceLines) ConsoleFormatter {
        return .{ .lines = lines };
    }

    pub fn write(self: *ConsoleFormatter, writer: anytype, diagnostics: []const Diagnostic) !void {
        if (diagnostics.len == 0) {
            try writer.writeAll(if (self.unread_path_count > 0)
                if (self.unparsed_file_count > 0)
                    "No issues found in the files that could be read and parsed.\n"
                else
                    "No issues found in the files that could be read.\n"
            else if (self.unparsed_file_count > 0)
                "No issues found in the files that parse.\n"
            else
                "No issues found.\n");
            return;
        }

        try writer.print("Found {d} issue(s):\n", .{diagnostics.len});
        for (diagnostics) |diag| {
            try diag.format(writer);

            const line = try self.lines.line(diag.file_path, diag.range.start.line) orelse continue;
            try writer.print("  {s}\n", .{line});
            try writeCarets(writer, line, diag.range);
        }
    }

    /// Marks the range on `line`, which is its first line. The indent keeps the tabs of the
    /// line, so that the carets stay under the text whatever the tab width is, and a
    /// character of several bytes takes one column.
    fn writeCarets(writer: anytype, line: []const u8, range: SourceRange) !void {
        const start = @min(range.start.column - 1, line.len);
        const end = if (range.end.line == range.start.line)
            std.math.clamp(range.end.column - 1, start, line.len)
        else
            @max(std.mem.trimEnd(u8, line, " \t").len, start);

        try writer.writeAll("  ");
        var indent = std.mem.splitScalar(u8, line[0..start], '\t');
        while (indent.next()) |between_tabs| {
            try writer.splatByteAll(' ', source_lines.columnCount(between_tabs));
            if (indent.index != null) try writer.writeByte('\t');
        }
        try writer.splatByteAll('^', @max(source_lines.columnCount(line[start..end]), 1));
        try writer.writeByte('\n');
    }
};

fn expectText(content: []const u8, range: SourceRange, expected: []const u8) !void {
    var lines = SourceLines.init(std.testing.allocator, compat.defaultContext());
    defer lines.deinit();
    try lines.add("a.zig", content);

    var output: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer output.deinit();
    var formatter = ConsoleFormatter.init(&lines);
    try formatter.write(&output.writer, &.{.{
        .file_path = "a.zig",
        .rule_id = "demo-rule",
        .severity = .warning,
        .message = "text",
        .range = range,
    }});

    const header = "Found 1 issue(s):\n";
    try std.testing.expectStringStartsWith(output.written(), header);
    const after_header = output.written()[header.len..];
    const location_end = std.mem.indexOfScalar(u8, after_header, '\n') orelse return error.TestUnexpectedResult;
    try std.testing.expectEqualStrings(expected, after_header[location_end + 1 ..]);
}

fn oneLine(start: usize, end: usize) SourceRange {
    return SourceRange.init(Location.init(1, start), Location.init(1, end));
}

test "one caret for each character of the range" {
    try expectText("const name = 1;\n", oneLine(7, 11),
        \\  const name = 1;
        \\        ^^^^
        \\
    );
    try expectText("x\n", oneLine(1, 2),
        \\  x
        \\  ^
        \\
    );
}

test "the indent keeps tabs and counts a character of several bytes once" {
    // The bytes before `name`: two tabs, a quoted string with a two-byte character, spaces.
    try expectText("\t\t\"é\" ++ name\r\n", oneLine(11, 15), "  \t\t\"é\" ++ name\n  \t\t       ^^^^\n");
    try expectText("é = 1;\n", oneLine(1, 3),
        \\  é = 1;
        \\  ^
        \\
    );
}

test "a range over several lines is marked to the end of its first line" {
    try expectText("  if (x) {  \n  }\n", SourceRange.init(Location.init(1, 3), Location.init(2, 4)),
        \\    if (x) {  
        \\    ^^^^^^^^
        \\
    );
}

test "a column after the end of the line gets one caret" {
    try expectText("ab\n", oneLine(9, 10),
        \\  ab
        \\    ^
        \\
    );
}
