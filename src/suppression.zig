const std = @import("std");
const CommentIterator = @import("comments.zig").CommentIterator;
const renamed_rules = @import("renamed_rules.zig");

const SuppressionError = error{
    OutOfMemory,
};

const LineRange = struct {
    start: usize,
    end: ?usize,
};

pub const SuppressionMap = struct {
    allocator: std.mem.Allocator,
    all_rules_suppressed_lines: std.AutoHashMap(usize, void),
    rule_specific_lines: std.StringHashMap(std.AutoHashMap(usize, void)),
    file_scope_ranges: std.StringHashMap(std.ArrayList(LineRange)),
    all_rules_file_scope_ranges: std.ArrayList(LineRange),

    pub fn init(allocator: std.mem.Allocator) SuppressionMap {
        return .{
            .allocator = allocator,
            .all_rules_suppressed_lines = std.AutoHashMap(usize, void).init(allocator),
            .rule_specific_lines = std.StringHashMap(std.AutoHashMap(usize, void)).init(allocator),
            .file_scope_ranges = std.StringHashMap(std.ArrayList(LineRange)).init(allocator),
            .all_rules_file_scope_ranges = .empty,
        };
    }

    pub fn deinit(self: *SuppressionMap) void {
        self.all_rules_suppressed_lines.deinit();
        var line_iter = self.rule_specific_lines.valueIterator();
        while (line_iter.next()) |line_set| {
            line_set.deinit();
        }
        self.rule_specific_lines.deinit();
        var range_iter = self.file_scope_ranges.valueIterator();
        while (range_iter.next()) |ranges| {
            ranges.deinit(self.allocator);
        }
        self.file_scope_ranges.deinit();
        self.all_rules_file_scope_ranges.deinit(self.allocator);
    }

    pub fn isSuppressed(self: *const SuppressionMap, line: usize, rule_id: []const u8) bool {
        if (self.all_rules_suppressed_lines.contains(line)) {
            return true;
        }

        if (self.rule_specific_lines.get(rule_id)) |lines_set| {
            if (lines_set.contains(line)) {
                return true;
            }
        }

        for (self.all_rules_file_scope_ranges.items) |range| {
            if (isLineInRange(line, range)) {
                return true;
            }
        }

        if (self.file_scope_ranges.get(rule_id)) |ranges| {
            for (ranges.items) |range| {
                if (isLineInRange(line, range)) {
                    return true;
                }
            }
        }

        return false;
    }

    fn isLineInRange(line: usize, range: LineRange) bool {
        if (line < range.start) return false;
        if (range.end) |end| {
            return line < end;
        }
        return true;
    }
};

pub const DirectiveKind = enum {
    next_line,
    file_scope,
    enable,
};

const DirectiveInfo = struct {
    prefix: []const u8,
    kind: DirectiveKind,
};

const directives = [_]DirectiveInfo{
    .{ .prefix = "zwanzig-disable-next-line", .kind = .next_line },
    .{ .prefix = "zwanzig-disable", .kind = .file_scope },
    .{ .prefix = "zwanzig-enable", .kind = .enable },
};

const name_padding = " \t\r";

/// A suppression comment.
pub const Directive = struct {
    kind: DirectiveKind,
    /// 1-based line of the comment.
    line: usize,
    /// The text after the `:` of the comment, which lists the rules. Null for a comment
    /// without `:`, which is about all rules.
    rule_list: ?[]const u8,
    /// Byte offset of `rule_list` in the content.
    rule_list_start: usize,

    pub fn ruleNames(self: Directive) RuleNameIterator {
        return .{
            .parts = std.mem.splitScalar(u8, self.rule_list orelse "", ','),
            .list_start = self.rule_list_start,
        };
    }
};

pub const RuleName = struct {
    name: []const u8,
    /// Byte offset of the name in the content.
    start: usize,
};

pub const RuleNameIterator = struct {
    parts: std.mem.SplitIterator(u8, .scalar),
    list_start: usize,

    pub fn next(self: *RuleNameIterator) ?RuleName {
        while (self.parts.next()) |part| {
            const name = std.mem.trim(u8, part, name_padding);
            if (name.len == 0) continue;
            return .{
                .name = name,
                .start = self.list_start + (@intFromPtr(name.ptr) - @intFromPtr(self.parts.buffer.ptr)),
            };
        }
        return null;
    }
};

/// Iterates over the suppression comments of a file. A directive is at the start of a `//`
/// comment or after a further `//` inside it, as in `/// zwanzig-disable`; text in a string
/// literal is not a comment. The keyword of a directive ends at the end of the comment, at
/// whitespace or at `:`, so `// zwanzig-disabled` is not a directive.
pub const DirectiveIterator = struct {
    content: []const u8,
    comments: CommentIterator,

    pub fn init(content: []const u8) DirectiveIterator {
        return .{ .content = content, .comments = CommentIterator.init(content) };
    }

    pub fn next(self: *DirectiveIterator) ?Directive {
        while (self.comments.next()) |comment| {
            var search_from = comment.start;
            while (std.mem.indexOfPos(u8, self.content[0..comment.end], search_from, "//")) |slashes| {
                if (self.directiveAt(slashes + 2, comment.end, comment.line)) |directive| return directive;
                search_from = slashes + 1;
            }
        }
        return null;
    }

    fn directiveAt(self: *const DirectiveIterator, after_slashes: usize, comment_end: usize, line: usize) ?Directive {
        const text = std.mem.trimStart(u8, self.content[after_slashes..comment_end], " \t");
        for (directives) |info| {
            if (!std.mem.startsWith(u8, text, info.prefix)) continue;
            const rest = text[info.prefix.len..];
            const rest_start = comment_end - rest.len;
            if (rest.len == 0 or std.mem.indexOfScalar(u8, name_padding, rest[0]) != null) {
                return .{ .kind = info.kind, .line = line, .rule_list = null, .rule_list_start = rest_start };
            }
            if (rest[0] == ':') {
                return .{ .kind = info.kind, .line = line, .rule_list = rest[1..], .rule_list_start = rest_start + 1 };
            }
        }
        return null;
    }
};

const ActiveSuppressions = struct {
    all_rules_start: ?usize,
    rule_starts: std.StringHashMap(usize),

    fn init(allocator: std.mem.Allocator) ActiveSuppressions {
        return .{
            .all_rules_start = null,
            .rule_starts = std.StringHashMap(usize).init(allocator),
        };
    }

    fn deinit(self: *ActiveSuppressions) void {
        self.rule_starts.deinit();
    }
};

pub fn parseSuppressions(
    allocator: std.mem.Allocator,
    content: []const u8,
) SuppressionError!SuppressionMap {
    var map = SuppressionMap.init(allocator);
    errdefer map.deinit();

    var active = ActiveSuppressions.init(allocator);
    defer active.deinit();

    var found = DirectiveIterator.init(content);
    while (found.next()) |directive| {
        if (directive.rule_list == null) {
            try applyDirectiveAllRules(&map, &active, directive.kind, directive.line);
        } else {
            try applyDirectiveWithRules(&map, &active, directive);
        }
    }

    if (active.all_rules_start) |start| {
        try map.all_rules_file_scope_ranges.append(allocator, .{ .start = start, .end = null });
    }
    var iter = active.rule_starts.iterator();
    while (iter.next()) |entry| {
        const ranges_entry = try map.file_scope_ranges.getOrPut(entry.key_ptr.*);
        if (!ranges_entry.found_existing) {
            ranges_entry.value_ptr.* = .empty;
        }
        try ranges_entry.value_ptr.append(allocator, .{ .start = entry.value_ptr.*, .end = null });
    }

    return map;
}

fn applyDirectiveAllRules(
    map: *SuppressionMap,
    active: *ActiveSuppressions,
    kind: DirectiveKind,
    directive_line: usize,
) SuppressionError!void {
    const target_line = directive_line + 1;

    switch (kind) {
        .next_line => {
            try map.all_rules_suppressed_lines.put(target_line, {});
        },
        .file_scope => {
            if (active.all_rules_start == null) {
                active.all_rules_start = directive_line;
            }
        },
        .enable => {
            if (active.all_rules_start) |start| {
                try map.all_rules_file_scope_ranges.append(map.allocator, .{ .start = start, .end = directive_line });
                active.all_rules_start = null;
            }
            var iter = active.rule_starts.iterator();
            while (iter.next()) |entry| {
                const ranges_entry = try map.file_scope_ranges.getOrPut(entry.key_ptr.*);
                if (!ranges_entry.found_existing) {
                    ranges_entry.value_ptr.* = .empty;
                }
                try ranges_entry.value_ptr.append(map.allocator, .{ .start = entry.value_ptr.*, .end = directive_line });
            }
            active.rule_starts.clearRetainingCapacity();
        },
    }
}

fn applyDirectiveWithRules(
    map: *SuppressionMap,
    active: *ActiveSuppressions,
    directive: Directive,
) SuppressionError!void {
    const kind = directive.kind;
    const directive_line = directive.line;
    const target_line = directive_line + 1;

    var names = directive.ruleNames();
    while (names.next()) |rule_name| {
        const rule_id = renamed_rules.currentName(rule_name.name);

        switch (kind) {
            .next_line => {
                const entry = try map.rule_specific_lines.getOrPut(rule_id);
                if (!entry.found_existing) {
                    entry.value_ptr.* = std.AutoHashMap(usize, void).init(map.allocator);
                }
                try entry.value_ptr.put(target_line, {});
            },
            .file_scope => {
                if (!active.rule_starts.contains(rule_id)) {
                    try active.rule_starts.put(rule_id, directive_line);
                }
            },
            .enable => {
                if (active.rule_starts.fetchRemove(rule_id)) |kv| {
                    const ranges_entry = try map.file_scope_ranges.getOrPut(rule_id);
                    if (!ranges_entry.found_existing) {
                        ranges_entry.value_ptr.* = .empty;
                    }
                    try ranges_entry.value_ptr.append(map.allocator, .{ .start = kv.value, .end = directive_line });
                }
            },
        }
    }
}

test "parseSuppressions: next-line all rules" {
    const allocator = std.testing.allocator;
    const content =
        \\const x = 1;
        \\// zwanzig-disable-next-line
        \\const y = 2;
        \\const z = 3;
    ;

    var map = try parseSuppressions(allocator, content);
    defer map.deinit();

    try std.testing.expect(!map.isSuppressed(1, "any-rule"));
    try std.testing.expect(!map.isSuppressed(2, "any-rule"));
    try std.testing.expect(map.isSuppressed(3, "any-rule"));
    try std.testing.expect(map.isSuppressed(3, "other-rule"));
    try std.testing.expect(!map.isSuppressed(4, "any-rule"));
}

test "parseSuppressions: the old name of a rule suppresses the rule that replaced it" {
    const content =
        \\// zwanzig-disable-next-line: return-local-ptr
        \\const x = 1;
        \\// zwanzig-disable: return-local-ptr
        \\const y = 2;
        \\// zwanzig-enable: stack-escape-engine
        \\const z = 3;
    ;

    var map = try parseSuppressions(std.testing.allocator, content);
    defer map.deinit();

    try std.testing.expect(map.isSuppressed(2, "stack-escape-engine"));
    try std.testing.expect(!map.isSuppressed(2, "todo"));
    try std.testing.expect(map.isSuppressed(4, "stack-escape-engine"));
    try std.testing.expect(!map.isSuppressed(6, "stack-escape-engine"));
}

test "parseSuppressions: next-line specific rules" {
    const allocator = std.testing.allocator;
    const content =
        \\// zwanzig-disable-next-line: empty-catch, todo
        \\const x = 1;
    ;

    var map = try parseSuppressions(allocator, content);
    defer map.deinit();

    try std.testing.expect(map.isSuppressed(2, "empty-catch"));
    try std.testing.expect(map.isSuppressed(2, "todo"));
    try std.testing.expect(!map.isSuppressed(2, "unused-decl"));
}

test "parseSuppressions: file scope suppression" {
    const allocator = std.testing.allocator;
    const content =
        \\const x = 1;
        \\// zwanzig-disable: todo
        \\const y = 2;
        \\const z = 3;
    ;

    var map = try parseSuppressions(allocator, content);
    defer map.deinit();

    try std.testing.expect(!map.isSuppressed(1, "todo"));
    try std.testing.expect(map.isSuppressed(2, "todo"));
    try std.testing.expect(map.isSuppressed(3, "todo"));
    try std.testing.expect(map.isSuppressed(4, "todo"));
    try std.testing.expect(!map.isSuppressed(1, "other-rule"));
    try std.testing.expect(!map.isSuppressed(4, "other-rule"));
}

test "parseSuppressions: file scope with re-enable" {
    const allocator = std.testing.allocator;
    const content =
        \\// zwanzig-disable: todo
        \\const x = 1;
        \\// zwanzig-enable: todo
        \\const y = 2;
    ;

    var map = try parseSuppressions(allocator, content);
    defer map.deinit();

    try std.testing.expect(map.isSuppressed(1, "todo"));
    try std.testing.expect(map.isSuppressed(2, "todo"));
    try std.testing.expect(!map.isSuppressed(3, "todo"));
    try std.testing.expect(!map.isSuppressed(4, "todo"));
}

test "parseSuppressions: all rules file scope" {
    const allocator = std.testing.allocator;
    const content =
        \\const x = 1;
        \\// zwanzig-disable
        \\const y = 2;
    ;

    var map = try parseSuppressions(allocator, content);
    defer map.deinit();

    try std.testing.expect(!map.isSuppressed(1, "any-rule"));
    try std.testing.expect(map.isSuppressed(2, "any-rule"));
    try std.testing.expect(map.isSuppressed(3, "any-rule"));
}

test "parseSuppressions: whitespace handling" {
    const allocator = std.testing.allocator;
    const content =
        \\//   zwanzig-disable-next-line:  empty-catch  ,  todo
        \\const x = 1;
    ;

    var map = try parseSuppressions(allocator, content);
    defer map.deinit();

    try std.testing.expect(map.isSuppressed(2, "empty-catch"));
    try std.testing.expect(map.isSuppressed(2, "todo"));
}

test "parseSuppressions: empty content" {
    const allocator = std.testing.allocator;
    const content = "";

    var map = try parseSuppressions(allocator, content);
    defer map.deinit();

    try std.testing.expect(!map.isSuppressed(1, "any-rule"));
}

test "parseSuppressions: no directives" {
    const allocator = std.testing.allocator;
    const content =
        \\// This is a regular comment
        \\const x = 1;
        \\// Another comment
    ;

    var map = try parseSuppressions(allocator, content);
    defer map.deinit();

    try std.testing.expect(!map.isSuppressed(1, "any-rule"));
    try std.testing.expect(!map.isSuppressed(2, "any-rule"));
    try std.testing.expect(!map.isSuppressed(3, "any-rule"));
}

test "parseSuppressions: all rules re-enable" {
    const allocator = std.testing.allocator;
    const content =
        \\// zwanzig-disable
        \\const x = 1;
        \\// zwanzig-enable
        \\const y = 2;
    ;

    var map = try parseSuppressions(allocator, content);
    defer map.deinit();

    try std.testing.expect(map.isSuppressed(1, "any-rule"));
    try std.testing.expect(map.isSuppressed(2, "any-rule"));
    try std.testing.expect(!map.isSuppressed(3, "any-rule"));
    try std.testing.expect(!map.isSuppressed(4, "any-rule"));
}

test "parseSuppressions: repeated disable preserves first start" {
    const allocator = std.testing.allocator;
    const content =
        \\// zwanzig-disable
        \\const x = 1;
        \\// zwanzig-disable
        \\const y = 2;
        \\// zwanzig-enable
        \\const z = 3;
    ;

    var map = try parseSuppressions(allocator, content);
    defer map.deinit();

    try std.testing.expect(map.isSuppressed(1, "any-rule"));
    try std.testing.expect(map.isSuppressed(2, "any-rule"));
    try std.testing.expect(map.isSuppressed(3, "any-rule"));
    try std.testing.expect(map.isSuppressed(4, "any-rule"));
    try std.testing.expect(!map.isSuppressed(5, "any-rule"));
    try std.testing.expect(!map.isSuppressed(6, "any-rule"));
}

test "parseSuppressions: repeated rule-specific disable preserves first start" {
    const allocator = std.testing.allocator;
    const content =
        \\// zwanzig-disable: todo
        \\const x = 1;
        \\// zwanzig-disable: todo
        \\const y = 2;
        \\// zwanzig-enable: todo
        \\const z = 3;
    ;

    var map = try parseSuppressions(allocator, content);
    defer map.deinit();

    try std.testing.expect(map.isSuppressed(1, "todo"));
    try std.testing.expect(map.isSuppressed(2, "todo"));
    try std.testing.expect(map.isSuppressed(3, "todo"));
    try std.testing.expect(map.isSuppressed(4, "todo"));
    try std.testing.expect(!map.isSuppressed(5, "todo"));
    try std.testing.expect(!map.isSuppressed(6, "todo"));
}

test "parseSuppressions: a directive in a string literal is not a suppression" {
    const allocator = std.testing.allocator;
    const content =
        \\const help = "// zwanzig-disable";
        \\const example =
        \\    \\// zwanzig-disable-next-line: todo
        \\    \\const x = 1;
        \\;
        \\const y = 2;
    ;

    var map = try parseSuppressions(allocator, content);
    defer map.deinit();

    for (1..7) |line| {
        try std.testing.expect(!map.isSuppressed(line, "todo"));
    }
}

test "parseSuppressions: a file with CRLF line ends" {
    const allocator = std.testing.allocator;
    const content = "// zwanzig-disable-next-line: todo, unused-decl\r\nconst x = 1;\r\n";

    var map = try parseSuppressions(allocator, content);
    defer map.deinit();

    try std.testing.expect(map.isSuppressed(2, "todo"));
    try std.testing.expect(map.isSuppressed(2, "unused-decl"));
}

test "DirectiveIterator: gives the kind, the line and the place of each rule name" {
    const content =
        \\// zwanzig-disable-next-line:  empty-catch-engine ,todo,
        \\const x = 1;
        \\    // zwanzig-disable
        \\// zwanzig-enable: unused-decl
        \\// a comment about zwanzig-disable is not a directive
    ;
    var found = DirectiveIterator.init(content);

    const first = found.next() orelse return error.TestExpectedDirective;
    try std.testing.expectEqual(DirectiveKind.next_line, first.kind);
    try std.testing.expectEqual(@as(usize, 1), first.line);
    var names = first.ruleNames();
    const empty_catch = names.next() orelse return error.TestExpectedRuleName;
    try std.testing.expectEqualStrings("empty-catch-engine", empty_catch.name);
    try std.testing.expectEqualStrings("empty-catch-engine", content[empty_catch.start..][0..empty_catch.name.len]);
    const todo = names.next() orelse return error.TestExpectedRuleName;
    try std.testing.expectEqualStrings("todo", todo.name);
    try std.testing.expectEqualStrings("todo", content[todo.start..][0..todo.name.len]);
    try std.testing.expectEqual(@as(?RuleName, null), names.next());

    const second = found.next() orelse return error.TestExpectedDirective;
    try std.testing.expectEqual(DirectiveKind.file_scope, second.kind);
    try std.testing.expectEqual(@as(usize, 3), second.line);
    try std.testing.expectEqual(@as(?[]const u8, null), second.rule_list);
    var no_names = second.ruleNames();
    try std.testing.expectEqual(@as(?RuleName, null), no_names.next());

    const third = found.next() orelse return error.TestExpectedDirective;
    try std.testing.expectEqual(DirectiveKind.enable, third.kind);
    try std.testing.expectEqual(@as(usize, 4), third.line);

    try std.testing.expectEqual(@as(?Directive, null), found.next());
}

test "parseSuppressions: directive text in a literal is not a directive" {
    const allocator = std.testing.allocator;
    const content =
        \\const a = "// zwanzig-disable";
        \\const b = "// zwanzig-disable-next-line";
        \\const c = '/'; const d = '/'; const e =
        \\    \\// zwanzig-disable: todo
        \\;
        \\const @"// zwanzig-disable" = 1;
    ;

    var map = try parseSuppressions(allocator, content);
    defer map.deinit();

    var line: usize = 1;
    while (line <= 8) : (line += 1) {
        try std.testing.expect(!map.isSuppressed(line, "todo"));
    }
}

test "parseSuppressions: directive after a literal with slashes" {
    const allocator = std.testing.allocator;
    const content =
        \\const url = "http://x"; // zwanzig-disable-next-line: todo
        \\const x = 1;
    ;

    var map = try parseSuppressions(allocator, content);
    defer map.deinit();

    try std.testing.expect(map.isSuppressed(2, "todo"));
    try std.testing.expect(!map.isSuppressed(2, "empty-catch"));
}

test "parseSuppressions: a directive after further slashes in a comment" {
    const allocator = std.testing.allocator;
    const content =
        \\/// zwanzig-disable-next-line: todo
        \\const x = 1;
        \\// see // zwanzig-disable-next-line: unused-decl
        \\const y = 2;
    ;

    var map = try parseSuppressions(allocator, content);
    defer map.deinit();

    try std.testing.expect(map.isSuppressed(2, "todo"));
    try std.testing.expect(map.isSuppressed(4, "unused-decl"));
}

test "DirectiveIterator: a longer word that starts with a directive keyword is not a directive" {
    const not_directives =
        \\// zwanzig-disabled for now
        \\// zwanzig-disable-all
        \\// zwanzig-disable-next-lines: todo
        \\// zwanzig-disable-next-line-please
        \\// zwanzig-enabled
        \\// zwanzig-enable_all: todo
    ;
    var none = DirectiveIterator.init(not_directives);
    try std.testing.expectEqual(@as(?Directive, null), none.next());

    var map = try parseSuppressions(std.testing.allocator, not_directives);
    defer map.deinit();
    for (1..8) |line| {
        try std.testing.expect(!map.isSuppressed(line, "todo"));
    }
}

test "DirectiveIterator: a directive keyword ends at the end of the comment, at whitespace or at ':'" {
    const content = "// zwanzig-disable-next-line\n" ++
        "// zwanzig-disable-next-line because of the generator\n" ++
        "// zwanzig-disable-next-line:todo\n" ++
        "// zwanzig-disable\r\n" ++
        "// zwanzig-disable\tfor this block\n" ++
        "// zwanzig-disable: todo\n" ++
        "// zwanzig-enable: todo\n" ++
        "// zwanzig-enable now\n" ++
        "// zwanzig-enable";
    const expected = [_]struct { kind: DirectiveKind, has_rules: bool }{
        .{ .kind = .next_line, .has_rules = false },
        .{ .kind = .next_line, .has_rules = false },
        .{ .kind = .next_line, .has_rules = true },
        .{ .kind = .file_scope, .has_rules = false },
        .{ .kind = .file_scope, .has_rules = false },
        .{ .kind = .file_scope, .has_rules = true },
        .{ .kind = .enable, .has_rules = true },
        .{ .kind = .enable, .has_rules = false },
        .{ .kind = .enable, .has_rules = false },
    };

    var found = DirectiveIterator.init(content);
    for (expected, 1..) |want, line| {
        const directive = found.next() orelse return error.TestExpectedDirective;
        try std.testing.expectEqual(want.kind, directive.kind);
        try std.testing.expectEqual(line, directive.line);
        try std.testing.expectEqual(want.has_rules, directive.rule_list != null);
    }
    try std.testing.expectEqual(@as(?Directive, null), found.next());
}
