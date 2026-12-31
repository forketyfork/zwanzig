const std = @import("std");
const Rule = @import("../rule.zig").Rule;
const RuleError = @import("../rule.zig").RuleError;
const Diagnostic = @import("../rule.zig").Diagnostic;
const Source = @import("../source.zig").Source;
const comments = @import("../comments.zig");
const Comment = comments.Comment;
const CommentIterator = comments.CommentIterator;

/// Rule that detects task-marker comments in Zig code.
/// Task-marker comments indicate unfinished work that should be tracked.
/// This rule scans `//`, `///` and `//!` comments for task markers and reports
/// each occurrence with its location.
pub const TodoCommentRule = struct {
    pub const rule: Rule = Rule{
        .name = "todo",
        .default_severity = .hint,
        .needs_syntax_tree = false,
        .checkFn = check,
    };

    fn check(
        src: *Source,
        allocator: std.mem.Allocator,
        diagnostics: *std.ArrayList(Diagnostic),
    ) RuleError!void {
        const content = src.getContent();

        var iter = CommentIterator.init(content);
        while (iter.next()) |comment| {
            const marker = findTodoMarker(content, comment) orelse continue;

            const comment_end = std.mem.trimEnd(u8, content[0..comment.end], " \t\r").len;
            const range = try src.byteRangeToSourceRange(marker.comment_start, comment_end);
            const diag = try Diagnostic.init(
                allocator,
                src.getFilePath(),
                "todo",
                .hint,
                extractTodoMessage(content[marker.todo_start..comment.end]),
                range,
            );
            try diagnostics.append(allocator, diag);
        }
    }

    const TodoMarker = struct {
        /// Offset of the `//` that the task marker follows.
        comment_start: usize,
        todo_start: usize,
    };

    /// Finds the first task marker that opens the comment or a comment nested in it: commented
    /// out code keeps its own trailing comment, and a marker there is still a task.
    fn findTodoMarker(content: []const u8, comment: Comment) ?TodoMarker {
        var search_from = comment.start;
        while (std.mem.indexOfPos(u8, content[0..comment.end], search_from, "//")) |comment_start| {
            var i = comment_start + 2;
            while (i < comment.end and (content[i] == '/' or content[i] == '!')) {
                i += 1;
            }
            while (i < comment.end and (content[i] == ' ' or content[i] == '\t')) {
                i += 1;
            }

            if (isTodoAt(content[0..comment.end], i) and isTodoBoundary(content[0..comment.end], i + 4)) {
                return .{ .comment_start = comment_start, .todo_start = i };
            }
            search_from = i;
        }
        return null;
    }

    fn isTodoAt(content: []const u8, pos: usize) bool {
        if (pos + 4 > content.len) return false;
        return (std.ascii.toLower(content[pos + 0]) == 't' and
            std.ascii.toLower(content[pos + 1]) == 'o' and
            std.ascii.toLower(content[pos + 2]) == 'd' and
            std.ascii.toLower(content[pos + 3]) == 'o');
    }

    fn isTodoBoundary(content: []const u8, pos: usize) bool {
        if (pos >= content.len) return true;
        const c = content[pos];
        return !std.ascii.isAlphanumeric(c) and c != '_';
    }

    fn extractTodoMessage(todo_content: []const u8) []const u8 {
        if (todo_content.len < 4) return "TODO comment found";

        var start: usize = 4;

        while (start < todo_content.len and (todo_content[start] == ':' or todo_content[start] == ' ' or todo_content[start] == '\t')) {
            start += 1;
        }

        if (start >= todo_content.len) {
            return "TODO comment found";
        }

        var end = todo_content.len;
        while (end > start and (todo_content[end - 1] == ' ' or todo_content[end - 1] == '\t' or todo_content[end - 1] == '\r')) {
            end -= 1;
        }

        if (end > start) {
            return todo_content[start..end];
        }

        return "TODO comment found";
    }
};
