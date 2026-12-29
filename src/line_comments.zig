//! Finds the `//` comments of Zig source text without the tokenizer, which drops comments.
//! A `//` inside a string literal, a character literal or a line of a multiline string
//! literal is not a comment.

const std = @import("std");

pub const LineComment = struct {
    /// Byte offset of the first character after `//`.
    text_start: usize,
    /// Byte offset of the end of the line, or of the content.
    end: usize,
    /// 1-based line number.
    line: usize,
};

pub const Iterator = struct {
    content: []const u8,
    index: usize = 0,
    line: usize = 1,

    pub fn init(content: []const u8) Iterator {
        return .{ .content = content };
    }

    pub fn next(self: *Iterator) ?LineComment {
        const content = self.content;
        while (self.index < content.len) {
            const char = content[self.index];
            switch (char) {
                '\n' => {
                    self.line += 1;
                    self.index += 1;
                },
                '"', '\'' => self.skipQuoted(char),
                '\\' => {
                    if (self.startsWith("\\\\")) {
                        self.index = self.endOfLine();
                    } else {
                        self.index += 1;
                    }
                },
                '/' => {
                    if (!self.startsWith("//")) {
                        self.index += 1;
                        continue;
                    }
                    const comment: LineComment = .{
                        .text_start = self.index + 2,
                        .end = self.endOfLine(),
                        .line = self.line,
                    };
                    self.index = comment.end;
                    return comment;
                },
                else => self.index += 1,
            }
        }
        return null;
    }

    fn startsWith(self: *const Iterator, prefix: []const u8) bool {
        return std.mem.startsWith(u8, self.content[self.index..], prefix);
    }

    fn endOfLine(self: *const Iterator) usize {
        return std.mem.indexOfScalarPos(u8, self.content, self.index, '\n') orelse self.content.len;
    }

    /// Moves past a string or character literal. Such a literal ends at its closing quote or,
    /// when the source is not valid, at the end of the line.
    fn skipQuoted(self: *Iterator, quote: u8) void {
        const content = self.content;
        self.index += 1;
        while (self.index < content.len) : (self.index += 1) {
            const char = content[self.index];
            if (char == '\n') return;
            if (char == '\\') {
                if (self.index + 1 < content.len and content[self.index + 1] != '\n') self.index += 1;
                continue;
            }
            if (char == quote) {
                self.index += 1;
                return;
            }
        }
    }
};

fn expectComments(expected: []const []const u8, expected_lines: []const usize, content: []const u8) !void {
    var comments = Iterator.init(content);
    for (expected, expected_lines) |text, line| {
        const comment = comments.next() orelse return error.TestExpectedComment;
        try std.testing.expectEqualStrings(text, content[comment.text_start..comment.end]);
        try std.testing.expectEqual(line, comment.line);
    }
    try std.testing.expectEqual(@as(?LineComment, null), comments.next());
}

test "Iterator: comments on their own line and after code" {
    try expectComments(&.{ " first", "! module doc", "/ doc", " trailing", "" }, &.{ 1, 2, 3, 4, 6 },
        \\// first
        \\//! module doc
        \\/// doc
        \\const x = 1 / 2; // trailing
        \\
        \\//
    );
}

test "Iterator: no comment inside a string, a character or a multiline string" {
    try expectComments(&.{ " real", " after a multiline string" }, &.{ 4, 9 },
        \\const url = "https://example.com // not a comment";
        \\const escaped = "a \" // still a string \\";
        \\const chars = [_]u8{ '/', '/', '"', '\'', '\\' };
        \\const after = "x"; // real
        \\const text =
        \\    \\// zwanzig-disable-next-line: todo
        \\    \\const y = "
        \\;
        \\// after a multiline string
        \\const name = @"// quoted identifier";
    );
}

test "Iterator: an unterminated literal ends at the end of its line" {
    try expectComments(
        &.{" next line"},
        &.{2},
        "const broken = \"no end // here\n// next line\n",
    );
    try expectComments(&.{}, &.{}, "const x = \"ends with a backslash \\");
}
