//! Finds the comments of Zig source text.
//!
//! Zig's tokenizer drops `//` comments, so they cannot be read from the token list. The
//! scanner here works on the text alone and therefore also on a file that does not parse.

const std = @import("std");

/// A `//`, `///` or `//!` comment. `start` is the offset of its first slash, `end` the offset
/// of the newline that ends it, or the length of the text. `line` is 1-based.
pub const Comment = struct {
    start: usize,
    end: usize,
    line: usize,
};

/// Yields the comments of a Zig source text in order.
///
/// `//` starts a comment only outside of a string literal (`"a//b"`, `@"a//b"`), a character
/// literal (`'/'`) and a multiline string literal line (`\\a // b`). A literal that is not
/// closed ends at the end of its line, as it does for Zig's tokenizer, so a syntax error
/// cannot hide the comments of the lines after it.
pub const CommentIterator = struct {
    content: []const u8,
    index: usize = 0,
    line: usize = 1,

    pub fn init(content: []const u8) CommentIterator {
        return .{ .content = content };
    }

    pub fn next(self: *CommentIterator) ?Comment {
        const content = self.content;
        while (self.index < content.len) {
            const c = content[self.index];
            const following: ?u8 = if (self.index + 1 < content.len) content[self.index + 1] else null;
            switch (c) {
                '\n' => {
                    self.line += 1;
                    self.index += 1;
                },
                '/' => {
                    if (following != '/') {
                        self.index += 1;
                        continue;
                    }
                    const start = self.index;
                    self.index = lineEnd(content, start);
                    return .{ .start = start, .end = self.index, .line = self.line };
                },
                '\\' => {
                    if (following == '\\') {
                        self.index = lineEnd(content, self.index);
                    } else {
                        self.index += 1;
                    }
                },
                '"', '\'' => self.index = quotedEnd(content, self.index),
                else => self.index += 1,
            }
        }
        return null;
    }

    fn lineEnd(content: []const u8, from: usize) usize {
        return std.mem.indexOfScalarPos(u8, content, from, '\n') orelse content.len;
    }

    /// Returns the offset after the literal that the quote at `open` starts: after its
    /// closing quote, or at the newline or the end of the text when it is not closed.
    fn quotedEnd(content: []const u8, open: usize) usize {
        const quote = content[open];
        var i = open + 1;
        while (i < content.len) : (i += 1) {
            const c = content[i];
            if (c == '\n') return i;
            if (c == quote) return i + 1;
            if (c == '\\' and i + 1 < content.len and content[i + 1] != '\n') i += 1;
        }
        return content.len;
    }
};

fn expectComments(content: []const u8, expected: []const []const u8) !void {
    var actual: std.ArrayList([]const u8) = .empty;
    defer actual.deinit(std.testing.allocator);

    var iter = CommentIterator.init(content);
    while (iter.next()) |comment| {
        try actual.append(std.testing.allocator, content[comment.start..comment.end]);
    }

    try std.testing.expectEqual(expected.len, actual.items.len);
    for (expected, actual.items) |expected_text, actual_text| {
        try std.testing.expectEqualStrings(expected_text, actual_text);
    }
}

test "CommentIterator: line, doc and top-level doc comments" {
    try expectComments(
        \\//! module
        \\/// doc
        \\const a = 1; // trailing
        \\// last
    , &.{ "//! module", "/// doc", "// trailing", "// last" });
}

test "CommentIterator: line numbers and offsets" {
    const content = "const a = 1;\n\n  // one\nconst b = \"//\"; // two";
    var iter = CommentIterator.init(content);

    const first = iter.next() orelse return error.TestExpectedComment;
    try std.testing.expectEqual(@as(usize, 3), first.line);
    try std.testing.expectEqual(@as(usize, 16), first.start);
    try std.testing.expectEqual(@as(usize, 22), first.end);

    const second = iter.next() orelse return error.TestExpectedComment;
    try std.testing.expectEqual(@as(usize, 4), second.line);
    try std.testing.expectEqualStrings("// two", content[second.start..second.end]);

    try std.testing.expectEqual(@as(?Comment, null), iter.next());
}

test "CommentIterator: a comment ends before a carriage return and newline pair's newline" {
    try expectComments("// a\r\nconst b = 1; // c\r\n", &.{ "// a\r", "// c\r" });
}

test "CommentIterator: slashes in a string literal are not a comment" {
    try expectComments(
        \\const url = "http://x/y"; // real
        \\const glob = "src/**";
        \\const s = "// not a comment";
    , &.{"// real"});
}

test "CommentIterator: escapes in a string literal" {
    try expectComments(
        \\const a = "a\"//b";
        \\const b = "a\\"; // after an escaped backslash
        \\const c = "\\\"//"; // after both
    , &.{ "// after an escaped backslash", "// after both" });
}

test "CommentIterator: character literals" {
    try expectComments(
        \\const a = '/'; const b = '/'; // one
        \\const c = '"'; // two
        \\const d = '\''; // three
        \\const e = '\\'; // four
        \\const f = "'"; // five
    , &.{ "// one", "// two", "// three", "// four", "// five" });
}

test "CommentIterator: a multiline string literal line has no comment" {
    try expectComments(
        \\const s =
        \\    \\ text // not a comment
        \\    \\// not a comment either
        \\    \\ "open
        \\; // real
    , &.{"// real"});
}

test "CommentIterator: a quoted identifier" {
    try expectComments(
        \\const @"quoted // identifier" = 1; // real
    , &.{"// real"});
}

test "CommentIterator: a comment holds quotes and further slashes" {
    try expectComments(
        \\// it's "open
        \\const a = 1; // b // c
    , &.{ "// it's \"open", "// b // c" });
}

test "CommentIterator: a literal that is not closed ends at the end of its line" {
    try expectComments(
        \\const a = "open // not a comment
        \\const b = 'x // not a comment
        \\const c = "ends with a backslash \
        \\// real
    , &.{"// real"});
}

test "CommentIterator: text without comments and text that ends inside a token" {
    try expectComments("", &.{});
    try expectComments("const a = 1 / 2;", &.{});
    try expectComments("const a = 1 /", &.{});
    try expectComments("const a = \"open", &.{});
    try expectComments("const a = \"open\\", &.{});
    try expectComments("\\", &.{});
    try expectComments("//", &.{"//"});
}
