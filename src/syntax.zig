//! Parses a source file for the analysis. A tree that comes from here is safe to walk.
//!
//! After a syntax error, the parser of Zig gives a tree in which parts of the code are missing,
//! and also parts that `std.zig.Ast` relies on, such as the return type of a function. The code
//! of a file with an error is therefore not in the tree: it has the tokens and no nodes.
//!
//! The parser and most of the analysis walk the code with recursion. The depth of the syntax
//! tree is therefore the depth of the native stack, and a file without a limit could overflow
//! it, which ends the run without any result. The parser reads a chain such as `a + b + c` in a
//! loop but gives a tree as deep as the chain is long, so the source does not have to look
//! nested. A file above the limit counts as one that does not parse.
//! `compat.analysis_stack_size` is the stack that the limit needs.

const std = @import("std");
const ast_walk = @import("ast_walk.zig");
const compat = @import("compat.zig");

const Ast = std.zig.Ast;
const Error = std.mem.Allocator.Error;

/// The deepest tree in the standard library and the compiler of Zig 0.16.0 has 162 levels. Generated
/// code can have a chain of thousands of operators.
pub const max_depth = 12_000;

pub const Syntax = struct {
    tree: Ast,
    /// The place where the code nests too deeply. The error in the tree is only a mark then.
    too_deep_at: ?Ast.TokenIndex = null,
};

/// The caller frees the tree with `allocator`. A tree with errors has no nodes below the root.
pub fn parse(allocator: std.mem.Allocator, source: [:0]const u8) Error!Syntax {
    if (try findTooManyOpenConstructs(allocator, source)) |token| {
        var tokens: Ast.TokenList = .empty;
        errdefer tokens.deinit(allocator);
        var tokenizer = std.zig.Tokenizer.init(source);
        while (true) {
            const next = tokenizer.next();
            try tokens.append(allocator, .{ .tag = next.tag, .start = @intCast(next.loc.start) });
            if (next.tag == .eof) break;
        }
        const errors = try allocator.dupe(Ast.Error, &.{tooDeepError(token)});
        errdefer allocator.free(errors);
        return .{ .tree = try treeWithoutNodes(allocator, source, tokens.slice(), errors), .too_deep_at = token };
    }

    var tree = try compat.parseAst(allocator, source);
    errdefer tree.deinit(allocator);
    const too_deep_at = if (tree.errors.len == 0)
        try findTooDeepNode(allocator, &tree) orelse return .{ .tree = tree }
    else
        null;

    const errors = try allocator.dupe(Ast.Error, if (too_deep_at) |token| &.{tooDeepError(token)} else tree.errors);
    errdefer allocator.free(errors);
    const stripped = try treeWithoutNodes(allocator, source, tree.tokens, errors);
    allocator.free(tree.errors);
    allocator.free(tree.extra_data);
    tree.nodes.deinit(allocator);
    return .{ .tree = stripped, .too_deep_at = too_deep_at };
}

fn tooDeepError(token: Ast.TokenIndex) Ast.Error {
    return .{ .tag = .expected_expr, .token = token };
}

/// The result owns `tokens` and `errors`; on an error, the caller still does.
fn treeWithoutNodes(allocator: std.mem.Allocator, source: [:0]const u8, tokens: Ast.TokenList.Slice, errors: []const Ast.Error) Error!Ast {
    var nodes: Ast.NodeList = .empty;
    errdefer nodes.deinit(allocator);
    try nodes.append(allocator, .{
        .tag = .root,
        .main_token = 0,
        .data = .{ .extra_range = .{ .start = @enumFromInt(0), .end = @enumFromInt(0) } },
    });
    return .{
        .source = source,
        .tokens = tokens,
        .nodes = nodes.toOwnedSlice(),
        .extra_data = &.{},
        .mode = .zig,
        .errors = errors,
    };
}

/// The first token at which the parser could be inside of more than `max_depth` constructs, counted
/// from the tokens alone. The count must never be too low, also in code with syntax errors. It can
/// be too high where the tokens do not tell whether a construct has ended.
fn findTooManyOpenConstructs(allocator: std.mem.Allocator, source: [:0]const u8) Error!?Ast.TokenIndex {
    var blocks: BlockFinder = .{ .allocator = allocator };
    defer blocks.deinit();
    if (try blocks.run(source) <= max_depth) return null;

    var counter: ConstructCounter = .{ .allocator = allocator, .may_be_block = blocks.may_be_block.items };
    defer counter.levels.deinit(allocator);
    try counter.levels.append(allocator, .{ .bracket = .eof, .comma_ends = true, .closes_operand = false });

    var tokenizer = std.zig.Tokenizer.init(source);
    var index: Ast.TokenIndex = 0;
    while (true) : (index += 1) {
        const tag = tokenizer.next().tag;
        if (tag == .eof) return null;
        try counter.next(tag);
        if (counter.open > max_depth) return index;
    }
}

/// Finds the braces that can hold statements. Only there, a comma does not end the constructs
/// before it: the parser is still inside of the `if` after `if (a) b, c = d`, because an `else` can
/// follow.
const BlockFinder = struct {
    allocator: std.mem.Allocator,
    /// For each `{` in the source.
    may_be_block: std.ArrayList(bool) = .empty,
    open: std.ArrayList(Bracket) = .empty,

    const Bracket = struct { tag: std.zig.Token.Tag, brace: usize, has_statement: bool = false };

    fn deinit(self: *BlockFinder) void {
        self.may_be_block.deinit(self.allocator);
        self.open.deinit(self.allocator);
    }

    fn close(self: *BlockFinder, opening: std.zig.Token.Tag) ?Bracket {
        const last_open = self.open.getLastOrNull() orelse return null;
        if (!endsLastOpen(last_open.tag, opening)) return null;
        return self.open.pop();
    }

    fn markStatement(self: *BlockFinder) void {
        if (self.open.items.len > 0) self.open.items[self.open.items.len - 1].has_statement = true;
    }

    /// Returns the number of tokens that can open a construct.
    fn run(self: *BlockFinder, source: [:0]const u8) Error!usize {
        var count: usize = 0;
        var tokenizer = std.zig.Tokenizer.init(source);
        var before: TokensBefore = .{};
        while (true) {
            const tag = tokenizer.next().tag;
            switch (tag) {
                .eof => return count,
                .l_paren, .l_bracket, .l_brace => {
                    count += 1;
                    try self.open.append(self.allocator, .{ .tag = tag, .brace = self.may_be_block.items.len });
                    // One that is not closed stays a block.
                    if (tag == .l_brace) try self.may_be_block.append(self.allocator, true);
                },
                .r_paren => _ = self.close(.l_paren),
                .r_bracket => {
                    count += 1;
                    _ = self.close(.l_bracket);
                },
                .r_brace => if (self.close(.l_brace)) |bracket| {
                    if (bracket.tag == .l_brace) self.may_be_block.items[bracket.brace] = bracket.has_statement;
                },
                .semicolon => self.markStatement(),
                // `.name = value` in a list is not an assignment.
                .equal => {
                    const is_field = before.last(0) == .identifier and before.last(1) == .period and (before.last(2) == .l_brace or before.last(2) == .comma);
                    if (!is_field) self.markStatement();
                },
                else => if (isStructural(tag) or isPrefix(tag)) {
                    count += 1;
                },
            }
            before.push(tag);
        }
    }
};

/// The tokens before the current one.
const TokensBefore = struct {
    tags: [3]std.zig.Token.Tag = @splat(.eof),
    count: usize = 0,

    fn push(self: *TokensBefore, tag: std.zig.Token.Tag) void {
        self.tags[self.count % self.tags.len] = tag;
        self.count += 1;
    }

    /// 0 is the last token.
    fn last(self: *const TokensBefore, distance: usize) std.zig.Token.Tag {
        if (distance >= self.count) return .eof;
        return self.tags[(self.count - 1 - distance) % self.tags.len];
    }
};

/// Whether a closing bracket ends the last open one. The parser skips the others after a syntax
/// error, and goes on in the innermost block or container. In a container it counts all kinds of
/// brackets together, so a `}` can stand for the end of a `(`, and the container stays open.
fn endsLastOpen(last_open: std.zig.Token.Tag, opening: std.zig.Token.Tag) bool {
    return last_open == opening or (opening == .l_brace and last_open != .eof);
}

const ConstructCounter = struct {
    allocator: std.mem.Allocator,
    may_be_block: []const bool,
    levels: std.ArrayList(Level) = .empty,
    /// The open brackets and the constructs in all of them.
    open: usize = 0,
    brace_count: usize = 0,
    /// The current token follows a complete operand, so an operator is a binary one.
    after_operand: bool = false,
    before: TokensBefore = .{},

    const Level = struct {
        /// The opening bracket, or `.eof` for the file.
        bracket: std.zig.Token.Tag,
        /// The constructs since the start of the statement or the element that last until its end.
        lasting: usize = 0,
        /// The prefix operators after them. A binary operator ends these.
        prefixes: usize = 0,
        /// A comma ends the element. False where it can be a part of a statement.
        comma_ends: bool,
        /// The bracket and what is in it are an operand.
        closes_operand: bool,
        /// The next `{` belongs to a container or a `switch`.
        expects_members: bool = false,
        /// Between the `|` of a capture.
        in_capture: bool = false,
    };

    fn next(self: *ConstructCounter, tag: std.zig.Token.Tag) Error!void {
        // `}` ends a statement, unless the next token goes on with the expression.
        if (self.before.last(0) == .r_brace and startsStatement(tag)) self.endElement();
        defer self.before.push(tag);

        const level = &self.levels.items[self.levels.items.len - 1];
        switch (tag) {
            .l_paren, .l_bracket, .l_brace => return self.openBracket(tag),
            .r_paren => return self.closeBracket(.l_paren),
            .r_bracket => return self.closeBracket(.l_bracket),
            .r_brace => return self.closeBracket(.l_brace),
            .semicolon => self.endElement(),
            .comma => if (level.comma_ends and !level.in_capture) self.endElement(),
            .pipe => {
                if (self.after_operand and !level.in_capture) self.endPrefixes() else level.in_capture = !level.in_capture;
            },
            .keyword_struct, .keyword_enum, .keyword_union, .keyword_opaque, .keyword_error => level.expects_members = true,
            .keyword_switch => {
                level.expects_members = true;
                self.addLasting();
            },
            .identifier,
            .builtin,
            .number_literal,
            .char_literal,
            .string_literal,
            .multiline_string_literal_line,
            .period_asterisk,
            .keyword_unreachable,
            => {
                self.after_operand = true;
                return;
            },
            .question_mark => if (self.before.last(0) == .period) {
                // `a.?`
                self.after_operand = true;
                return;
            } else self.addPrefix(),
            // The right side of `E!T` is a type of its own, which can have another `!`.
            .bang => if (self.after_operand) self.addLasting() else self.addPrefix(),
            else => {
                if (isStructural(tag)) {
                    self.addLasting();
                } else if (isPrefix(tag) and !self.after_operand) {
                    self.addPrefix();
                } else if (self.after_operand and tag != .period and tag != .colon) {
                    self.endPrefixes();
                }
            },
        }
        self.after_operand = false;
    }

    fn openBracket(self: *ConstructCounter, tag: std.zig.Token.Tag) Error!void {
        const level = &self.levels.items[self.levels.items.len - 1];
        var opened: Level = .{ .bracket = tag, .comma_ends = true, .closes_operand = self.after_operand };
        switch (tag) {
            .l_paren => {
                const is_header = isHeader(self.before.last(0)) or (self.before.last(0) == .identifier and self.before.last(1) == .keyword_fn);
                opened.closes_operand = !is_header;
            },
            .l_brace => {
                opened.comma_ends = level.expects_members or !self.may_be_block[self.brace_count];
                // The end of a block is not told apart from the end of `T{}`.
                opened.closes_operand = false;
                level.expects_members = false;
                self.brace_count += 1;
            },
            else => {},
        }
        self.open += 1;
        try self.levels.append(self.allocator, opened);
        self.after_operand = false;
    }

    fn closeBracket(self: *ConstructCounter, opening: std.zig.Token.Tag) void {
        const level = self.levels.items[self.levels.items.len - 1];
        if (!endsLastOpen(level.bracket, opening)) {
            self.after_operand = false;
            return;
        }
        self.open -= 1 + level.lasting + level.prefixes;
        self.levels.items.len -= 1;
        // The brackets of `[4]T` and `[]T` are a part of a type that goes on.
        if (opening == .l_bracket and !level.closes_operand) self.addPrefix();
        self.after_operand = level.closes_operand;
    }

    fn addPrefix(self: *ConstructCounter) void {
        self.levels.items[self.levels.items.len - 1].prefixes += 1;
        self.open += 1;
    }

    /// The operators before the construct are outside of it, so they last as long.
    fn addLasting(self: *ConstructCounter) void {
        const level = &self.levels.items[self.levels.items.len - 1];
        level.lasting += level.prefixes + 1;
        level.prefixes = 0;
        self.open += 1;
    }

    fn endPrefixes(self: *ConstructCounter) void {
        const level = &self.levels.items[self.levels.items.len - 1];
        self.open -= level.prefixes;
        level.prefixes = 0;
    }

    fn endElement(self: *ConstructCounter) void {
        const level = &self.levels.items[self.levels.items.len - 1];
        self.open -= level.lasting + level.prefixes;
        level.lasting = 0;
        level.prefixes = 0;
        level.in_capture = false;
        level.expects_members = false;
    }
};

/// Tokens that start a construct with another expression, type or statement at its end, which
/// includes the binary operators after it. An `else` goes on with the construct before it.
fn isStructural(tag: std.zig.Token.Tag) bool {
    return switch (tag) {
        .equal_angle_bracket_right,
        .keyword_anyframe,
        .keyword_break,
        .keyword_comptime,
        .keyword_continue,
        .keyword_defer,
        .keyword_errdefer,
        .keyword_fn,
        .keyword_for,
        .keyword_if,
        .keyword_nosuspend,
        .keyword_resume,
        .keyword_return,
        .keyword_suspend,
        .keyword_switch,
        .keyword_while,
        => true,
        else => false,
    };
}

/// Tokens that are an operator before an operand or a type, unless they follow an operand.
fn isPrefix(tag: std.zig.Token.Tag) bool {
    return switch (tag) {
        .ampersand, .asterisk, .bang, .keyword_try, .minus, .minus_percent, .question_mark, .tilde => true,
        else => compat.isDoubleAsteriskToken(tag),
    };
}

/// Tokens before parentheses that are not an operand: more of the construct follows them.
fn isHeader(tag: std.zig.Token.Tag) bool {
    return switch (tag) {
        .colon,
        .keyword_addrspace,
        .keyword_align,
        .keyword_asm,
        .keyword_callconv,
        .keyword_enum,
        .keyword_fn,
        .keyword_for,
        .keyword_if,
        .keyword_linksection,
        .keyword_struct,
        .keyword_switch,
        .keyword_union,
        .keyword_volatile,
        .keyword_while,
        => true,
        else => false,
    };
}

/// Tokens that cannot go on with an expression that ends with `}`.
fn startsStatement(tag: std.zig.Token.Tag) bool {
    return switch (tag) {
        .identifier,
        .builtin,
        .doc_comment,
        .keyword_break,
        .keyword_comptime,
        .keyword_const,
        .keyword_continue,
        .keyword_defer,
        .keyword_errdefer,
        .keyword_export,
        .keyword_extern,
        .keyword_fn,
        .keyword_for,
        .keyword_if,
        .keyword_inline,
        .keyword_noinline,
        .keyword_nosuspend,
        .keyword_pub,
        .keyword_return,
        .keyword_suspend,
        .keyword_switch,
        .keyword_test,
        .keyword_threadlocal,
        .keyword_try,
        .keyword_var,
        .keyword_while,
        => true,
        else => false,
    };
}

const NodeAt = struct { node: u32, depth: u32 };

/// The first token of a node that lies deeper than `max_depth`. It keeps its own stack.
fn findTooDeepNode(allocator: std.mem.Allocator, tree: *const Ast) Error!?Ast.TokenIndex {
    // A tree with fewer nodes than levels cannot be too deep.
    if (tree.nodes.len <= max_depth) return null;

    var pending: Pending = .{ .allocator = allocator };
    defer pending.nodes.deinit(allocator);
    try pending.addAll(tree.rootDecls(), 1);
    while (pending.nodes.pop()) |next| {
        if (next.depth > max_depth) return tree.nodeMainToken(@enumFromInt(next.node));
        pending.depth = next.depth + 1;
        try pending.addChildren(tree, next.node);
    }
    return null;
}

const Pending = struct {
    allocator: std.mem.Allocator,
    nodes: std.ArrayList(NodeAt) = .empty,
    /// The depth of the nodes that `visitChild` adds.
    depth: u32 = 1,

    fn addAll(self: *Pending, nodes: []const Ast.Node.Index, depth: u32) Error!void {
        for (nodes) |node| try self.nodes.append(self.allocator, .{ .node = @intFromEnum(node), .depth = depth });
    }

    fn addOptional(self: *Pending, node: Ast.Node.OptionalIndex) Error!void {
        if (node.unwrap()) |present| try self.addAll(&.{present}, self.depth);
    }

    /// Adds all children of the node, also those that `ast_walk.walkChildren` leaves to its
    /// callers.
    fn addChildren(self: *Pending, tree: *const Ast, node: u32) Error!void {
        const index: Ast.Node.Index = @enumFromInt(node);
        var container_buffer: [2]Ast.Node.Index = undefined;
        if (tree.fullContainerDecl(&container_buffer, index)) |container| {
            try self.addOptional(container.ast.arg);
            return self.addAll(container.ast.members, self.depth);
        }
        switch (tree.nodeTag(index)) {
            .fn_decl => {
                const proto, const body = tree.nodeData(index).node_and_node;
                return self.addAll(&.{ proto, body }, self.depth);
            },
            .fn_proto, .fn_proto_simple, .fn_proto_one, .fn_proto_multi => {
                var buffer: [1]Ast.Node.Index = undefined;
                const proto = tree.fullFnProto(&buffer, index) orelse return;
                try self.addAll(proto.ast.params, self.depth);
                for ([_]Ast.Node.OptionalIndex{ proto.ast.return_type, proto.ast.align_expr, proto.ast.addrspace_expr, proto.ast.section_expr, proto.ast.callconv_expr }) |part| {
                    try self.addOptional(part);
                }
            },
            .@"asm" => {
                const full = tree.asmFull(index);
                try self.addAll(&.{full.ast.template}, self.depth);
                try self.addAll(full.ast.items, self.depth);
                try self.addOptional(full.ast.clobbers);
            },
            .asm_output => try self.addOptional(tree.nodeData(index).opt_node_and_token[0]),
            .simple_var_decl, .local_var_decl, .global_var_decl, .aligned_var_decl => {
                const full = tree.fullVarDecl(index) orelse return;
                for ([_]Ast.Node.OptionalIndex{ full.ast.type_node, full.ast.align_node, full.ast.addrspace_node, full.ast.section_node, full.ast.init_node }) |part| {
                    try self.addOptional(part);
                }
            },
            else => {
                if (compat.legacyAsmNodes(tree, index)) |nodes| {
                    try self.addAll(&.{nodes.template}, self.depth);
                    return self.addAll(nodes.items, self.depth);
                }
                try ast_walk.walkChildren(Pending, tree, node, self, visitChild);
            },
        }
    }

    fn visitChild(_: *const Ast, child: u32, self: *Pending) Error!void {
        try self.nodes.append(self.allocator, .{ .node = child, .depth = self.depth });
    }
};

/// Parses `prefix ++ part ** count ++ suffix` and returns whether it nests too deeply.
fn isTooDeep(prefix: []const u8, part: []const u8, count: usize, suffix: []const u8) !bool {
    const allocator = std.testing.allocator;
    var source: std.ArrayList(u8) = .empty;
    defer source.deinit(allocator);
    try source.appendSlice(allocator, prefix);
    for (0..count) |_| try source.appendSlice(allocator, part);
    try source.appendSlice(allocator, suffix);
    try source.append(allocator, 0);

    errdefer std.debug.print("{s} ({s}) x {d} {s}\n", .{ prefix, part, count, suffix });
    var syntax = try parse(allocator, source.items[0 .. source.items.len - 1 :0]);
    defer syntax.tree.deinit(allocator);
    const token = syntax.too_deep_at orelse return false;
    try std.testing.expect(token < syntax.tree.tokens.len);
    try std.testing.expectEqual(@as(usize, 1), syntax.tree.errors.len);
    try std.testing.expectEqual(@as(usize, 0), syntax.tree.rootDecls().len);
    try std.testing.expectEqual(std.zig.Token.Tag.eof, syntax.tree.tokens.items(.tag)[syntax.tree.tokens.len - 1]);
    return true;
}

test "a chain of operators, calls or field accesses is too deep above the limit" {
    for ([_][]const u8{ " + 1", " - 1", ".a", "()", "[0]", ".*", ".?", " and b", " orelse b", " catch b", " ++ b" }) |link| {
        try std.testing.expect(!try isTooDeep("const x = b", link, max_depth - 10, ";"));
        try std.testing.expect(try isTooDeep("const x = b", link, max_depth + 10, ";"));
    }
}

test "the chain is found in every part of the code" {
    const chains = [_][2][]const u8{
        .{ "var x: u8 align(1", ") = 1;" },
        .{ "var x: u8 linksection(1", ") = 1;" },
        .{ "var x: u8 addrspace(1", ") = 1;" },
        .{ "const x: [1", "]u8 = undefined;" },
        .{ "const S = struct { a: u8 align(1", ") = 1 };" },
        .{ "fn f() align(1", ") void {}" },
        .{ "fn f(a: [1", "]u8) void {}" },
        .{ "comptime { asm (\"\" : : [a] \"r\" (1", ")); }" },
        .{ "comptime { asm (1", " : : [a] \"r\" (b)); }" },
        .{ "test { switch (a) { 1", " => {}, else => {} } }" },
    };
    for (chains) |chain| {
        try std.testing.expect(try isTooDeep(chain[0], " + 1", max_depth + 10, chain[1]));
    }
}

test "code that would make the parser recurse too deeply is not parsed" {
    const links = [_][]const u8{
        "(",                     "{",             "[",                                 "-",                     "!",
        "*",                     "?",             "&",                                 "try ",                  "[]",
        "[4]",                   "if (a) ",       "struct { a: ",                      "return ",               "if (a) b else ",
        "continue ",             "continue :b ",  "break :b ",                         "a!",                    "for (a, b) |x, y| ",
        "for (a, 0..) |x, y| *", "- if (a) b + ", "-(a) + (",                          "fn (a: b, c) *",        "fn f() *",
        "fn f() []",             "fn f() [*:0]",  "for (a, b) |x, y| c else ",         "switch (a) { b, c => ", "struct {}{ - ",
        "a[b, ",                 "a(b, ",         ".{ .a = 1, .b = if (a) b else c, ",
    };
    for (links) |link| try std.testing.expect(try isTooDeep("const x = ", link, 4 * max_depth, "b"));

    // After an error in a container, the parser counts all kinds of brackets together.
    for ([_][]const u8{ "const x = opaque { ) ( }, ", "struct { ! ( }, a: ", "const a = struct { + ( } ; " }) |link| {
        try std.testing.expect(try isTooDeep("const S = struct { ", link, 4 * max_depth, ""));
        try std.testing.expect(try isTooDeep("", link, 4 * max_depth, ""));
    }

    // Function types and prototypes end with a type.
    try std.testing.expect(try isTooDeep("fn f() ", "[]", max_depth + 10, "u8 {}"));

    const statements = [_][]const u8{
        "{ ",                                  "{ ); ",                  "{ ]; ",                    "const a = struct { ); ",
        "struct { ) , ",                       "if (a) b, c = d else ",  "while (a) b, c = d else ", "for (a) |x| b, c = d else ",
        "if (a) b, const c, var e = d else ",  "b: { if (a) b, c = d; ", "defer ",                   "if (a) {} else ",
        "{ if (a) .{ b, c }, d = e else { x;",
    };
    for (statements) |link| {
        try std.testing.expect(try isTooDeep("fn f() void { ", link, 4 * max_depth, ""));
        try std.testing.expect(try isTooDeep("fn f() void { ", link, 4 * max_depth, "x; }"));
    }
}

test "wide code is not deep" {
    const wide = [_][3][]const u8{
        .{ "", "fn f(a: *?u8, b: [4]u8) !void { if (a) {} else {} }\n", "" },
        .{ "fn f() void {\n", "if (!a) { b(-1); } else if (b) { return; }\nwhile (&a) {}\nfor (a, b) |x, *y| {}\n", "}" },
        .{ "fn f() void {\n", "a, b = if (c) d else e;\nswitch (a) { 1, 2 => -1, else => |x| x }\n", "}" },
        .{ "const x = .{", " .{ -1, try b, *u8 }, .{ .a = -b, .c = if (d) e else f }, ", "};" },
        .{ "const x = .{", " .a = if (c) 1 else 2, .b = switch (d) { 1 => 2, else => 3 }, ", "};" },
        .{ "const x = T{", " .a = if (c) 1 else 2, .b = fn () void, ", "};" },
        .{ "const x = T{", " -1, if (a) b else c, [_]u8{ 1, 2 }, ", "};" },
        .{ "const x = switch (a) {", " .b, .c => -1, .d => |*y| if (y) 1 else 2, ", "};" },
        .{ "const S = struct {", " a: *?[]const u8 = &.{}, b: fn (u8) *u8, ", " const y = 1; };" },
        .{ "const E = error {", " A, B, ", "};" },
        .{ "", "a: *u8, b: []const u8 = if (c) d else e, ", "const y = 1;" },
        .{ "const x = f(", "-1, if (a) b else c, &d, ", ");" },
    };
    for (wide) |code| try std.testing.expect(!try isTooDeep(code[0], code[1], max_depth + 1000, code[2]));

    // Each link has one level.
    try std.testing.expect(!try isTooDeep("fn f() void { if (a) b()", " else if (a) b()", max_depth - 10, "; }"));
    try std.testing.expect(try isTooDeep("fn f() void { if (a) b()", " else if (a) b()", max_depth + 10, "; }"));

    // Binary operators and element accesses go on with the same construct.
    try std.testing.expect(!try isTooDeep("const x = 0", " + a[0] * -b[1] + (c - d) - f(&e).?", 3000, ";"));
}

test "a file with a syntax error has its tokens and its error, and no nodes" {
    const allocator = std.testing.allocator;
    var syntax = try parse(allocator, "fn f(g fn ()) void {}\nconst a = 1;\n");
    defer syntax.tree.deinit(allocator);
    try std.testing.expectEqual(null, syntax.too_deep_at);
    try std.testing.expect(syntax.tree.errors.len > 0);
    try std.testing.expectEqual(@as(usize, 1), syntax.tree.nodes.len);
    try std.testing.expectEqual(@as(usize, 0), syntax.tree.rootDecls().len);
    try std.testing.expectEqualStrings("const", syntax.tree.tokenSlice(11));
}

fn parseWithFailingAllocator(allocator: std.mem.Allocator, source: [:0]const u8) !void {
    var syntax = try parse(allocator, source);
    syntax.tree.deinit(allocator);
}

test "parsing frees everything when the memory ends" {
    for ([_][:0]const u8{ "const a = 1;", "const a = ;" }) |source| {
        try std.testing.checkAllAllocationFailures(std.testing.allocator, parseWithFailingAllocator, .{source});
    }
}

test "the tokens before the current one come in their order" {
    var before: TokensBefore = .{};
    try std.testing.expectEqual(.eof, before.last(0));
    for ([_]std.zig.Token.Tag{ .comma, .period, .identifier, .equal }) |tag| before.push(tag);
    try std.testing.expectEqual(.equal, before.last(0));
    try std.testing.expectEqual(.identifier, before.last(1));
    try std.testing.expectEqual(.period, before.last(2));
}
