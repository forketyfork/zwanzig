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

/// The deepest tree in the standard library and the compiler of Zig 0.16.0 has 162 levels.
pub const max_depth = 5000;

/// The limit for the parser, which can recurse more than once for one level of the tree.
const max_open_constructs = 2 * max_depth;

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

/// The first token at which the parser could be inside of more than `max_open_constructs`
/// constructs, counted from the tokens alone. The count is never too low: it takes every token
/// that can make the parser recurse for one that does, until the statement ends.
fn findTooManyOpenConstructs(allocator: std.mem.Allocator, source: [:0]const u8) Error!?Ast.TokenIndex {
    // The constructs since the start of the statement, for each open bracket.
    var levels: std.ArrayList(u32) = .empty;
    defer levels.deinit(allocator);
    try levels.append(allocator, 0);
    var open: usize = 0;
    var after_block = false;

    var tokenizer = std.zig.Tokenizer.init(source);
    var index: Ast.TokenIndex = 0;
    while (true) : (index += 1) {
        const tag = tokenizer.next().tag;
        const level = &levels.items[levels.items.len - 1];
        // `}` ends a statement, unless the next token goes on with the expression.
        if (after_block and startsStatement(tag)) {
            open -= level.*;
            level.* = 0;
        }
        after_block = tag == .r_brace;

        switch (tag) {
            .eof => return null,
            .l_paren, .l_brace, .l_bracket => {
                try levels.append(allocator, 0);
                open += 1;
            },
            .r_paren, .r_brace, .r_bracket => if (levels.items.len > 1) {
                open -= 1 + level.*;
                levels.items.len -= 1;
                // `[]` can be the start of a type: `[][]u8`.
                if (tag == .r_bracket) {
                    levels.items[levels.items.len - 1] += 1;
                    open += 1;
                }
            },
            .semicolon, .comma => {
                open -= level.*;
                level.* = 0;
            },
            else => if (canRecurse(tag) or compat.isDoubleAsteriskToken(tag)) {
                level.* += 1;
                open += 1;
            },
        }
        if (open > max_open_constructs) return index;
    }
}

/// Tokens after which the parser can read another expression, type or statement of the same
/// kind before it returns. A binary operator does not count: the parser reads a chain of them in
/// a loop, and an operand can nest only through one of the other tokens.
fn canRecurse(tag: std.zig.Token.Tag) bool {
    return switch (tag) {
        .bang,
        .minus,
        .minus_percent,
        .tilde,
        .ampersand,
        .asterisk,
        .question_mark,
        .equal_angle_bracket_right,
        .keyword_anyframe,
        .keyword_catch,
        .keyword_comptime,
        .keyword_defer,
        .keyword_else,
        .keyword_errdefer,
        .keyword_fn,
        .keyword_for,
        .keyword_if,
        .keyword_nosuspend,
        .keyword_orelse,
        .keyword_resume,
        .keyword_return,
        .keyword_break,
        .keyword_suspend,
        .keyword_switch,
        .keyword_try,
        .keyword_while,
        => true,
        else => false,
    };
}

fn startsStatement(tag: std.zig.Token.Tag) bool {
    return switch (tag) {
        .identifier,
        .builtin,
        .doc_comment,
        .l_brace,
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

    /// Adds the children of the node, also those that `ast_walk.walkChildren` leaves to its
    /// callers: the prototype of a function, the members of a container and the operands of an
    /// `asm`.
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
                try self.addAll(full.ast.items, self.depth);
            },
            else => try ast_walk.walkChildren(Pending, tree, node, self, visitChild),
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

    var syntax = try parse(allocator, source.items[0 .. source.items.len - 1 :0]);
    defer syntax.tree.deinit(allocator);
    const token = syntax.too_deep_at orelse {
        try std.testing.expectEqual(@as(usize, 0), syntax.tree.errors.len);
        return false;
    };
    try std.testing.expect(token < syntax.tree.tokens.len);
    try std.testing.expectEqual(@as(usize, 1), syntax.tree.errors.len);
    try std.testing.expectEqual(@as(usize, 0), syntax.tree.rootDecls().len);
    try std.testing.expectEqual(std.zig.Token.Tag.eof, syntax.tree.tokens.items(.tag)[syntax.tree.tokens.len - 1]);
    return true;
}

test "a chain of operators, calls or field accesses is too deep above the limit" {
    for ([_][]const u8{ " + 1", ".a", "()", "[0]", ".*", " and b", " orelse b", " ++ b" }) |link| {
        errdefer std.debug.print("link '{s}'\n", .{link});
        try std.testing.expect(!try isTooDeep("const x = b", link, max_depth - 10, ";"));
        try std.testing.expect(try isTooDeep("const x = b", link, max_depth + 10, ";"));
    }
}

test "code that would make the parser recurse too deeply is not parsed" {
    for ([_][]const u8{ "(", "{", "[", "-", "!", "*", "?", "&", "try ", "[]", "if (a) ", "struct { a: ", "return ", "if (a) b else " }) |link| {
        errdefer std.debug.print("link '{s}'\n", .{link});
        try std.testing.expect(try isTooDeep("const x = ", link, 4 * max_open_constructs, "b"));
    }
}

test "many statements and declarations are not deep" {
    try std.testing.expect(!try isTooDeep("", "fn f(a: *?u8) !void { if (a) {} else {} }\n", 3000, ""));
    try std.testing.expect(!try isTooDeep("fn f() void {\n", "if (!a) { b(-1); } else if (b) { return; }\nwhile (&a) {}\n", 6000, "}"));
    try std.testing.expect(!try isTooDeep("const x = .{", " .{ -1, try b, *u8 },", 6000, "};"));
    try std.testing.expect(!try isTooDeep("const x = switch (a) {", " .b => -1,", 6000, "};"));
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
