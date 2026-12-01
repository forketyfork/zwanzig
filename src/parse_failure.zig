//! The first syntax error of a file that the embedded Zig parser rejects.
//!
//! Rules that need the syntax tree skip such a file; rules that read the text still run. The
//! CLI lists these files so that a clean run is not mistaken for a run that checked them. A file written for
//! another Zig release than the embedded frontend is the usual cause.

const std = @import("std");
const compat = @import("compat.zig");

pub const ParseFailure = struct {
    file_path: []u8,
    /// 1-based.
    line: usize,
    /// 1-based.
    column: usize,
    message: []u8,

    pub fn deinit(self: *ParseFailure, allocator: std.mem.Allocator) void {
        allocator.free(self.file_path);
        allocator.free(self.message);
        self.* = undefined;
    }

    pub fn clone(self: ParseFailure, allocator: std.mem.Allocator) std.mem.Allocator.Error!ParseFailure {
        const file_path = try allocator.dupe(u8, self.file_path);
        errdefer allocator.free(file_path);
        return .{
            .file_path = file_path,
            .line = self.line,
            .column = self.column,
            .message = try allocator.dupe(u8, self.message),
        };
    }

    /// Describes the first error of `tree`, or returns null when the tree has none.
    pub fn fromTree(
        allocator: std.mem.Allocator,
        file_path: []const u8,
        tree: *const std.zig.Ast,
    ) std.mem.Allocator.Error!?ParseFailure {
        if (tree.errors.len == 0) return null;
        const first = tree.errors[0];

        var message: std.Io.Writer.Allocating = .init(allocator);
        defer message.deinit();
        tree.renderError(first, &message.writer) catch return error.OutOfMemory;

        const owned_path = try allocator.dupe(u8, file_path);
        errdefer allocator.free(owned_path);
        const owned_message = try message.toOwnedSlice();
        const location = tree.tokenLocation(0, first.token);
        return .{
            .file_path = owned_path,
            .line = location.line + 1,
            .column = location.column + tree.errorOffset(first) + 1,
            .message = owned_message,
        };
    }

    pub fn lessThan(_: void, a: ParseFailure, b: ParseFailure) bool {
        return std.mem.lessThan(u8, a.file_path, b.file_path);
    }
};

fn parseFailureOf(allocator: std.mem.Allocator, source: [:0]const u8) !?ParseFailure {
    var tree = try compat.parseAst(allocator, source);
    defer tree.deinit(allocator);
    return ParseFailure.fromTree(allocator, "demo.zig", &tree);
}

test "a file without syntax errors has no parse failure" {
    const failure = try parseFailureOf(std.testing.allocator, "const x = 1;\n");
    try std.testing.expect(failure == null);
}

test "the first syntax error gets a 1-based position and a message" {
    var failure = (try parseFailureOf(std.testing.allocator, "const a = 1;\nconst x = ;\n")) orelse return error.TestUnexpectedResult;
    defer failure.deinit(std.testing.allocator);

    try std.testing.expectEqualStrings("demo.zig", failure.file_path);
    try std.testing.expectEqual(@as(usize, 2), failure.line);
    try std.testing.expectEqual(@as(usize, 11), failure.column);
    try std.testing.expect(std.mem.indexOf(u8, failure.message, "expected") != null);
}

test "an error reported after a token points past that token" {
    var failure = (try parseFailureOf(std.testing.allocator, "const x = 1\n")) orelse return error.TestUnexpectedResult;
    defer failure.deinit(std.testing.allocator);

    try std.testing.expectEqual(@as(usize, 1), failure.line);
    try std.testing.expectEqual(@as(usize, 12), failure.column);
}

test "clone owns its message" {
    var failure = (try parseFailureOf(std.testing.allocator, "const x = ;\n")) orelse return error.TestUnexpectedResult;
    defer failure.deinit(std.testing.allocator);

    var copy = try failure.clone(std.testing.allocator);
    defer copy.deinit(std.testing.allocator);

    try std.testing.expect(copy.message.ptr != failure.message.ptr);
    try std.testing.expect(copy.file_path.ptr != failure.file_path.ptr);
    try std.testing.expectEqualStrings(failure.message, copy.message);
}
