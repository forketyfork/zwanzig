//! Adds the statements of one function to its graph.
//!
//! A node of the graph stands for a statement. An expression gets nodes of its own only where
//! control can leave it, or where a part of it is not always evaluated and has statements: a `try`,
//! `x orelse return`, a labeled block. These nodes come before the node of the statement that
//! holds the expression, because the statement takes effect last.

const std = @import("std");
const graph = @import("../graph.zig");
const ids = @import("../../ids.zig");
const ast_walk = @import("../../ast_walk.zig");
const type_exprs = @import("../../analysis/type_exprs.zig");
const semantic_types = @import("../../semantic/types.zig");
const source_range = @import("source_range.zig");
const type_annotation = @import("type_annotation.zig");
const conditionals = @import("conditionals.zig");
const errors = @import("errors.zig");
const loops = @import("loops.zig");
const switches = @import("switches.zig");
const Source = @import("../../source.zig").Source;
const TypeContext = @import("../../type_context.zig").TypeContext;

const Ast = std.zig.Ast;
const Cfg = graph.Cfg;
const EdgeKind = graph.EdgeKind;
const IrNode = graph.IrNode;
const IrTag = graph.IrTag;
const CfgNodeId = ids.CfgNodeId;

pub const Error = std.mem.Allocator.Error || error{InvalidAst};

/// The point that control has reached: behind `node`. The next node attaches there with an edge
/// of `kind`. The functions of the builder return null where control does not get past the code.
pub const Cursor = struct {
    node: CfgNodeId,
    kind: EdgeKind = .normal,
};

/// A construct that a `break` or a `continue` can name.
pub const JumpTarget = struct {
    label: ?[]const u8,
    kind: union(enum) {
        block,
        /// The edge that a `continue` takes, to the continue expression or to the loop entry.
        loop: struct { next: CfgNodeId, kind: EdgeKind },
        @"switch": *switches.Dispatch,
    },
    /// The node behind the construct, where a `break` goes.
    exit: CfgNodeId,
};

pub const FlowBuilder = struct {
    allocator: std.mem.Allocator,
    type_context: ?*TypeContext,
    cfg: *Cfg,
    source: *Source,
    tree: *const Ast,
    semantics: *const semantic_types.File,
    /// The constructs around the current code, the innermost one last.
    targets: std.ArrayList(JumpTarget) = .empty,
    /// For each node of the graph, whether an edge goes to it.
    reached: std.ArrayList(bool) = .empty,

    pub fn deinit(self: *FlowBuilder) void {
        self.targets.deinit(self.allocator);
        self.reached.deinit(self.allocator);
    }

    // The graph.

    pub fn add(self: *FlowBuilder, ir_node: IrNode) Error!CfgNodeId {
        try self.reached.append(self.allocator, false);
        return self.cfg.addNode(ir_node);
    }

    /// Adds a node without code, where paths meet.
    pub fn addMerge(self: *FlowBuilder) Error!CfgNodeId {
        return self.add(IrNode.init(.nop));
    }

    /// Adds the node of `ast_node` behind the cursor.
    pub fn append(self: *FlowBuilder, at: Cursor, tag: IrTag, ast_node: u32) Error!Cursor {
        return self.appendNode(at, try self.irNode(tag, ast_node));
    }

    pub fn appendNode(self: *FlowBuilder, at: Cursor, ir_node: IrNode) Error!Cursor {
        const node = try self.add(ir_node);
        try self.connect(at, node);
        return .{ .node = node };
    }

    pub fn irNode(self: *FlowBuilder, tag: IrTag, ast_node: u32) Error!IrNode {
        return IrNode.initFull(tag, ast_node, try source_range.getSourceRange(self.source, ast_node));
    }

    pub fn connect(self: *FlowBuilder, from: Cursor, to: CfgNodeId) Error!void {
        try self.cfg.addEdgeWithKind(from.node, to, from.kind);
        self.reached.items[ids.cfgIndex(to)] = true;
    }

    /// Connects the cursor with an edge of the given kind. A cursor that already asks for a kind,
    /// such as the `try_success` of a last `try`, gets a node in between, so that both stay.
    pub fn connectAs(self: *FlowBuilder, from: Cursor, to: CfgNodeId, kind: EdgeKind) Error!void {
        const node = if (from.kind == .normal) from.node else (try self.appendNode(from, IrNode.init(.nop))).node;
        try self.connect(.{ .node = node, .kind = kind }, to);
    }

    /// The cursor behind a node where paths meet, or null when no path gets there.
    pub fn behind(self: *const FlowBuilder, merge: CfgNodeId) ?Cursor {
        return if (self.reached.items[ids.cfgIndex(merge)]) .{ .node = merge } else null;
    }

    // Statements.

    /// Adds a statement, or an expression whose value is the one of the code around it.
    pub fn statement(self: *FlowBuilder, node: u32, at: Cursor) Error!?Cursor {
        const tree = self.tree;
        switch (tree.nodeTag(@enumFromInt(node))) {
            .@"comptime" => {
                const child = @intFromEnum(tree.nodeData(@enumFromInt(node)).node);
                if (!ast_walk.isBlockTag(tree.nodeTag(@enumFromInt(child)))) return self.statement(child, at);
                return self.comptimeBlock(child, try self.append(at, .expr, node));
            },
            .@"nosuspend", .@"suspend" => return self.statement(@intFromEnum(tree.nodeData(@enumFromInt(node)).node), at),
            .grouped_expression => return self.statement(@intFromEnum(tree.nodeData(@enumFromInt(node)).node_and_token[0]), at),
            .simple_var_decl, .local_var_decl, .global_var_decl, .aligned_var_decl => {
                const decl = tree.fullVarDecl(@enumFromInt(node)) orelse unreachable;
                const init_end = if (decl.ast.init_node.unwrap()) |init|
                    (try self.expression(@intFromEnum(init), at)) orelse return null
                else
                    at;
                const ir_node = type_annotation.annotateWithType(self.type_context, try self.irNode(.var_decl, node), self.source, node);
                return try self.appendNode(init_end, ir_node);
            },
            .assign => {
                const lhs, const rhs = tree.nodeData(@enumFromInt(node)).node_and_node;
                const operands_end = (try self.operands(node, at)) orelse return null;
                const range = try source_range.getSourceRange(self.source, node);
                return try self.appendNode(operands_end, IrNode.initAssign(node, @intFromEnum(lhs), @intFromEnum(rhs), range));
            },
            .call, .call_comma, .call_one, .call_one_comma, .builtin_call, .builtin_call_comma, .builtin_call_two, .builtin_call_two_comma => {
                const operands_end = (try self.operands(node, at)) orelse return null;
                const call_end = try self.append(operands_end, .call, node);
                return if (self.semantics.expr(node).isNoReturnCall()) null else call_end;
            },
            .@"defer" => return try self.append(at, .defer_stmt, node),
            .@"errdefer" => return try self.append(at, .errdefer_stmt, node),
            .@"return" => {
                const operands_end = (try self.operands(node, at)) orelse return null;
                const ret = try self.append(operands_end, .ret, node);
                try self.connectAs(ret, self.cfg.exit, .jump);
                return null;
            },
            .@"break" => return self.jump(node, at),
            .@"continue" => return self.jump(node, at),
            .unreachable_literal => {
                _ = try self.append(at, .unreachable_stmt, node);
                return null;
            },
            .@"if", .if_simple => return conditionals.addIf(self, node, at),
            .@"orelse" => return conditionals.addOrelse(self, node, at),
            .@"try", .@"catch" => return self.expression(node, at),
            .@"switch", .switch_comma => return switches.addSwitch(self, node, at),
            .@"while", .while_simple, .while_cont => return loops.addWhile(self, node, at),
            .@"for", .for_simple => return loops.addFor(self, node, at),
            .block, .block_semicolon, .block_two, .block_two_semicolon => return self.block(node, at),
            else => {
                const operands_end = (try self.operands(node, at)) orelse return null;
                return try self.append(operands_end, .expr, node);
            },
        }
    }

    fn block(self: *FlowBuilder, node: u32, at: Cursor) Error!?Cursor {
        var buffer: [2]Ast.Node.Index = undefined;
        const statements = self.tree.blockStatements(&buffer, @enumFromInt(node)) orelse unreachable;
        const label = self.blockLabel(node) orelse return self.sequence(statements, at);

        const exit = try self.addMerge();
        try self.targets.append(self.allocator, .{ .label = label, .kind = .block, .exit = exit });
        const end = try self.sequence(statements, at);
        _ = self.targets.pop();
        if (end) |cursor| try self.connect(cursor, exit);
        return self.behind(exit);
    }

    /// The statements behind one that control does not get past are left out of the graph.
    fn sequence(self: *FlowBuilder, statements: []const Ast.Node.Index, start: Cursor) Error!?Cursor {
        var at = start;
        for (statements) |node| at = (try self.statement(@intFromEnum(node), at)) orelse return null;
        return at;
    }

    /// A block that the compiler runs has no run-time states, so the graph has no nodes for its
    /// statements. The jumps out of it, such as a `return`, start at `at`.
    fn comptimeBlock(self: *FlowBuilder, node: u32, at: Cursor) Error!?Cursor {
        const first_node = self.cfg.nodes.items.len;
        const first_edge = self.cfg.edges.items.len;
        const end = try self.block(node, at);

        const is_added = struct {
            fn call(id: CfgNodeId, first: usize) bool {
                return ids.cfgIndex(id) >= first;
            }
        }.call;
        var kept = first_edge;
        for (self.cfg.edges.items[first_edge..]) |edge| {
            if (is_added(edge.to, first_node)) continue;
            self.cfg.edges.items[kept] = .initWithKind(at.node, edge.to, if (is_added(edge.from, first_node)) edge.kind else at.kind);
            kept += 1;
        }
        self.cfg.edges.shrinkRetainingCapacity(kept);
        self.cfg.nodes.shrinkRetainingCapacity(first_node);
        self.reached.shrinkRetainingCapacity(first_node);
        for (self.targets.items) |target| {
            if (target.kind != .@"switch") continue;
            const dispatch = target.kind.@"switch";
            if (dispatch.redispatch) |redispatch| {
                if (is_added(redispatch, first_node)) dispatch.redispatch = null;
            }
        }
        return if (end == null) null else at;
    }

    fn blockLabel(self: *const FlowBuilder, node: u32) ?[]const u8 {
        const brace = self.tree.nodeMainToken(@enumFromInt(node));
        if (brace < 2 or self.tree.tokenTag(brace - 1) != .colon or self.tree.tokenTag(brace - 2) != .identifier) return null;
        return self.tree.tokenSlice(brace - 2);
    }

    /// `break` and `continue`, with or without a label and a value.
    fn jump(self: *FlowBuilder, node: u32, at: Cursor) Error!?Cursor {
        const tree = self.tree;
        const opt_label, const opt_value = tree.nodeData(@enumFromInt(node)).opt_token_and_opt_node;
        const operands_end = (try self.operands(node, at)) orelse return null;
        const from = try self.append(operands_end, .expr, node);

        // The compiler rejects a jump without a target. The path ends there.
        const target = self.findTarget(if (opt_label.unwrap()) |token| tree.tokenSlice(token) else null) orelse return null;
        if (tree.nodeTag(@enumFromInt(node)) == .@"break") {
            try self.connectAs(from, target.exit, .jump);
            return null;
        }
        switch (target.kind) {
            .block => {},
            .loop => |loop| try self.connectAs(from, loop.next, loop.kind),
            .@"switch" => |dispatch| try dispatch.addContinue(self, from, if (opt_value.unwrap()) |value| @intFromEnum(value) else null),
        }
        return null;
    }

    /// The construct with the label, or the innermost loop for a jump without one.
    fn findTarget(self: *const FlowBuilder, label: ?[]const u8) ?JumpTarget {
        var index = self.targets.items.len;
        while (index > 0) {
            index -= 1;
            const target = self.targets.items[index];
            if (label) |name| {
                if (std.mem.eql(u8, target.label orelse continue, name)) return target;
            } else if (target.kind == .loop) return target;
        }
        return null;
    }

    // Expressions.

    /// Adds the nodes for the control flow in an expression, in the order of evaluation. The
    /// expression itself gets no node: the statement that uses its value has one.
    pub fn expression(self: *FlowBuilder, node: u32, at: Cursor) Error!?Cursor {
        const tree = self.tree;
        switch (tree.nodeTag(@enumFromInt(node))) {
            .@"try" => return errors.addTry(self, node, at),
            .@"catch" => return errors.addCatch(self, node, at),
            .@"orelse" => {
                const lhs, const rhs = tree.nodeData(@enumFromInt(node)).node_and_node;
                if (self.hasFlow(@intFromEnum(rhs))) return conditionals.addOrelse(self, node, at);
                return self.expression(@intFromEnum(lhs), at);
            },
            .bool_and, .bool_or => {
                const lhs, const rhs = tree.nodeData(@enumFromInt(node)).node_and_node;
                if (self.hasFlow(@intFromEnum(rhs))) return conditionals.addShortCircuit(self, node, at);
                return self.expression(@intFromEnum(lhs), at);
            },
            .@"if", .if_simple => {
                const full = tree.fullIf(@enumFromInt(node)) orelse unreachable;
                const else_has_flow = if (full.ast.else_expr.unwrap()) |else_node| self.hasFlow(@intFromEnum(else_node)) else false;
                if (else_has_flow or self.hasFlow(@intFromEnum(full.ast.then_expr))) return conditionals.addIf(self, node, at);
                return self.expression(@intFromEnum(full.ast.cond_expr), at);
            },
            .@"comptime" => {
                const child = @intFromEnum(tree.nodeData(@enumFromInt(node)).node);
                if (!ast_walk.isBlockTag(tree.nodeTag(@enumFromInt(child)))) return self.expression(child, at);
                return self.comptimeBlock(child, at);
            },
            .@"switch",
            .switch_comma,
            .@"while",
            .while_simple,
            .while_cont,
            .@"for",
            .for_simple,
            .block,
            .block_semicolon,
            .block_two,
            .block_two_semicolon,
            .@"return",
            .@"break",
            .@"continue",
            .unreachable_literal,
            => return self.statement(node, at),
            else => {
                if (self.isNotEvaluated(node)) return at;
                if (self.semantics.expr(node).isNoReturnCall()) return self.statement(node, at);
                return self.operands(node, at);
            },
        }
    }

    const Operands = struct {
        flow: *FlowBuilder,
        at: ?Cursor,
        stop: bool = false,

        fn visit(_: *const Ast, node: u32, self: *Operands) Error!void {
            const at = self.at orelse unreachable;
            self.at = try self.flow.expression(node, at);
            self.stop = self.at == null;
        }
    };

    /// Adds the nodes for the control flow in the operands of a statement or an expression.
    pub fn operands(self: *FlowBuilder, node: u32, at: Cursor) Error!?Cursor {
        var visitor: Operands = .{ .flow = self, .at = at };
        try ast_walk.walkChildren(Operands, self.tree, node, &visitor, Operands.visit);
        return visitor.at;
    }

    const FlowSearch = struct {
        flow: *const FlowBuilder,
        stop: bool = false,

        fn visit(_: *const Ast, node: u32, self: *FlowSearch) error{}!void {
            self.stop = self.flow.hasFlow(node);
        }
    };

    /// True when `expression` adds a node for a part of the expression.
    pub fn hasFlow(self: *const FlowBuilder, node: u32) bool {
        switch (self.tree.nodeTag(@enumFromInt(node))) {
            .@"try",
            .@"catch",
            .@"switch",
            .switch_comma,
            .@"while",
            .while_simple,
            .while_cont,
            .@"for",
            .for_simple,
            .@"return",
            .@"break",
            .@"continue",
            .unreachable_literal,
            => return true,
            .block, .block_semicolon, .block_two, .block_two_semicolon => {
                var buffer: [2]Ast.Node.Index = undefined;
                return (self.tree.blockStatements(&buffer, @enumFromInt(node)) orelse unreachable).len != 0;
            },
            else => {
                if (self.isNotEvaluated(node)) return false;
                if (self.semantics.expr(node).isNoReturnCall()) return true;
                var search: FlowSearch = .{ .flow = self };
                ast_walk.walkChildren(FlowSearch, self.tree, node, &search, FlowSearch.visit) catch |err| switch (err) {};
                return search.stop;
            },
        }
    }

    /// `@TypeOf(...)` only takes the type of its operands.
    fn isNotEvaluated(self: *const FlowBuilder, node: u32) bool {
        const name = type_exprs.builtinCallName(self.tree, node) orelse return false;
        return std.mem.eql(u8, name, "@TypeOf");
    }
};

/// The graph of the last function of a source, with each node named by its code.
const TestFlow = struct {
    source: Source,
    cfg: Cfg,

    const CfgBuilder = @import("../builder.zig").CfgBuilder;
    const allocator = std.testing.allocator;

    fn init(code: [:0]const u8) !TestFlow {
        var source = Source.init(allocator, "test.zig", code);
        errdefer source.deinit();
        const tree = try source.ast();
        try std.testing.expectEqual(0, tree.errors.len);
        const root_decls = tree.rootDecls();
        var builder = CfgBuilder.init(allocator);
        const cfg = (try builder.buildFromFn(&source, ids.astId(@intFromEnum(root_decls[root_decls.len - 1])))) orelse return error.TestUnexpectedResult;
        return .{ .source = source, .cfg = cfg };
    }

    fn deinit(self: *TestFlow) void {
        self.cfg.deinit();
        self.source.deinit();
    }

    /// Null for a node that only joins or starts other code.
    fn name(self: *TestFlow, node: graph.CfgNode) !?[]const u8 {
        const tree = try self.source.ast();
        const ir_node = node.ir_node;
        switch (ir_node.tag) {
            .fn_entry => return "entry",
            .fn_exit => return "exit",
            .nop, .loop_body, .block => return null,
            // The condition stands for the branch. A `for` and the values of `continue` have none.
            .branch => return if (ir_node.operand_node) |condition| tree.getNodeSource(@enumFromInt(condition)) else "switch",
            .loop_header => return if (ir_node.operand_node) |condition| tree.getNodeSource(@enumFromInt(condition)) else "for",
            else => return tree.getNodeSource(@enumFromInt(ir_node.ast_node orelse unreachable)),
        }
    }

    fn find(self: *TestFlow, code: []const u8) !?CfgNodeId {
        var found: ?CfgNodeId = null;
        for (self.cfg.nodes.items) |node| {
            if (!std.mem.eql(u8, (try self.name(node)) orelse continue, code)) continue;
            if (found != null) return error.AmbiguousNode;
            found = node.index;
        }
        return found;
    }

    fn collectNext(self: *TestFlow, from: CfgNodeId, visited: []bool, out: *std.ArrayList([]const u8)) !void {
        for (self.cfg.edges.items) |edge| {
            const to = ids.cfgIndex(edge.to);
            if (edge.from != from or visited[to]) continue;
            visited[to] = true;
            if (try self.name(self.cfg.nodes.items[to])) |code| {
                try out.append(allocator, code);
            } else try self.collectNext(edge.to, visited, out);
        }
    }

    /// Checks which code can run directly after `code`.
    fn expectNext(self: *TestFlow, code: []const u8, expected: []const []const u8) !void {
        const from = (try self.find(code)) orelse {
            std.debug.print("no node for: {s}\n", .{code});
            return error.NoSuchNode;
        };
        const visited = try allocator.alloc(bool, self.cfg.nodeCount());
        defer allocator.free(visited);
        @memset(visited, false);
        var actual: std.ArrayList([]const u8) = .empty;
        defer actual.deinit(allocator);
        try self.collectNext(from, visited, &actual);

        const matches = actual.items.len == expected.len and for (expected) |wanted| {
            for (actual.items) |next| {
                if (std.mem.eql(u8, next, wanted)) break;
            } else break false;
        } else true;
        if (matches) return;
        std.debug.print("after: {s}\n", .{code});
        for (actual.items) |next| std.debug.print("  runs: {s}\n", .{next});
        for (expected) |wanted| std.debug.print("  expected: {s}\n", .{wanted});
        return error.TestExpectedEqual;
    }

    fn expectAbsent(self: *TestFlow, code: []const u8) !void {
        try std.testing.expectEqual(null, try self.find(code));
    }

    fn expectEdgeKind(self: *TestFlow, from: []const u8, to: []const u8, kind: EdgeKind) !void {
        const from_node = (try self.find(from)) orelse return error.NoSuchNode;
        const to_node = (try self.find(to)) orelse return error.NoSuchNode;
        for (self.cfg.edges.items) |edge| {
            if (edge.from == from_node and edge.to == to_node) return std.testing.expectEqual(kind, edge.kind);
        }
        return error.NoSuchEdge;
    }
};

test "break and continue leave the statements behind them out" {
    var flow = try TestFlow.init(
        \\fn f(a: bool, b: bool, c: bool) void {
        \\    while (a) {
        \\        if (b) {
        \\            one();
        \\            continue;
        \\        }
        \\        if (c) break;
        \\        two();
        \\    }
        \\    three();
        \\}
    );
    defer flow.deinit();
    try flow.expectNext("a", &.{ "b", "three()" });
    try flow.expectNext("b", &.{ "one()", "c" });
    try flow.expectNext("continue", &.{"a"});
    try flow.expectNext("c", &.{ "break", "two()" });
    try flow.expectNext("break", &.{"three()"});
    try flow.expectNext("two()", &.{"a"});
    try flow.expectEdgeKind("continue", "a", .loop_back);
    try flow.expectEdgeKind("two()", "a", .loop_back);
}

test "continue runs the continue expression, and break does not" {
    var flow = try TestFlow.init(
        \\fn f(a: bool, b: bool) void {
        \\    var i: u32 = 0;
        \\    while (a) : (i += 1) {
        \\        if (b) continue else break;
        \\    }
        \\    three();
        \\}
    );
    defer flow.deinit();
    try flow.expectNext("continue", &.{"i += 1"});
    try flow.expectNext("i += 1", &.{"a"});
    try flow.expectNext("break", &.{"three()"});
}

test "the else of a loop runs only without a break" {
    inline for (.{ "while (a)", "for (items)" }, .{ "a", "for" }, .{ "", "|_| " }) |head, header, capture| {
        var flow = try TestFlow.init("fn f(a: bool, b: bool, items: []u8) void {\n" ++
            head ++ " " ++ capture ++ "{ if (b) break; one(); } else { two(); }\nthree();\n}");
        defer flow.deinit();
        try flow.expectNext(header, &.{ "b", "two()" });
        try flow.expectNext("break", &.{"three()"});
        try flow.expectNext("one()", &.{header});
        try flow.expectNext("two()", &.{"three()"});
    }
}

test "a label names the loop that a jump leaves or continues" {
    var flow = try TestFlow.init(
        \\fn f(a: bool, b: bool, c: bool) void {
        \\    outer: while (a) : (next()) {
        \\        for (0..9) |_| {
        \\            if (b) continue :outer;
        \\            if (c) break :outer;
        \\            one();
        \\        }
        \\        two();
        \\    }
        \\    three();
        \\}
    );
    defer flow.deinit();
    try flow.expectNext("continue :outer", &.{"next()"});
    try flow.expectNext("break :outer", &.{"three()"});
    try flow.expectNext("one()", &.{"for"});
    try flow.expectNext("for", &.{ "b", "two()" });
}

test "a break in the else of a loop leaves the outer loop" {
    var flow = try TestFlow.init(
        \\fn f(a: bool, b: bool) void {
        \\    while (a) {
        \\        while (b) {} else break;
        \\        one();
        \\    }
        \\    two();
        \\}
    );
    defer flow.deinit();
    try flow.expectNext("b", &.{ "b", "break" });
    try flow.expectNext("break", &.{"two()"});
    try flow.expectAbsent("one()");
}

test "an endless loop ends only with a jump" {
    var endless = try TestFlow.init(
        \\fn f() void {
        \\    while (true) { one(); }
        \\    two();
        \\}
    );
    defer endless.deinit();
    try endless.expectNext("one()", &.{"true"});
    try endless.expectNext("true", &.{"one()"});
    try endless.expectAbsent("two()");

    var left = try TestFlow.init(
        \\fn f() void {
        \\    while (true) { const x = next() orelse break; _ = x; }
        \\    two();
        \\}
    );
    defer left.deinit();
    try left.expectNext("break", &.{"two()"});
    try left.expectNext("next()", &.{ "break", "const x = next() orelse break" });
}

test "the condition of a loop runs in each iteration" {
    var flow = try TestFlow.init(
        \\fn f() !void {
        \\    while (try next()) |x| { if (x) continue; one(); }
        \\}
    );
    defer flow.deinit();
    const condition = "try next()";
    var try_node: ?CfgNodeId = null;
    var header: ?CfgNodeId = null;
    for (flow.cfg.nodes.items) |node| {
        if (node.ir_node.tag == .try_expr) try_node = node.index;
        if (node.ir_node.tag == .loop_header) header = node.index;
    }
    try std.testing.expect(try_node != null and header != null);
    try flow.expectNext("continue", &.{condition});
    try flow.expectNext("one()", &.{condition});
    for (flow.cfg.edges.items) |edge| {
        if (edge.kind == .loop_back) try std.testing.expect(edge.to != header.?);
    }
}

test "a jump in an operand comes before the statement" {
    inline for (.{
        "const x = a orelse break;",
        "x = a orelse break;",
        "call(1, a orelse break);",
        "x += (a orelse break) + 1;",
        "_ = Pair{ .first = a orelse break };",
        "const x, const y = .{ a orelse break, 1 };",
    }) |statement| {
        var flow = try TestFlow.init("fn f(a: ?u8) void { var x: u8 = 0; while (cond()) { " ++ statement ++ " } last(); }");
        defer flow.deinit();
        try flow.expectNext("break", &.{"last()"});
        try flow.expectNext("a", &.{ "break", statement[0 .. statement.len - 1] });
        try flow.expectNext(statement[0 .. statement.len - 1], &.{"cond()"});
    }
}

test "every form of a value can leave" {
    var flow = try TestFlow.init(
        \\fn f(a: ?u8, b: bool, k: enum { x, y, z }) !u8 {
        \\    for (0..9) |_| {
        \\        const v1 = g() catch continue;
        \\        const v2 = if (b) v1 else break;
        \\        const v3 = switch (k) { .x => 1, .y => continue, .z => return 3 };
        \\        const v4 = try h(a orelse return 4);
        \\        use(v2, v3, v4);
        \\    }
        \\    return 5;
        \\}
    );
    defer flow.deinit();
    try flow.expectNext("b", &.{ "v1", "break" });
    try flow.expectNext("v1", &.{"const v2 = if (b) v1 else break"});
    try flow.expectNext("break", &.{"return 5"});
    try flow.expectNext("k", &.{ "1", "continue", "return 3" });
    try flow.expectNext("a", &.{ "return 4", "try h(a orelse return 4)" });
    try flow.expectNext("try h(a orelse return 4)", &.{ "exit", "const v4 = try h(a orelse return 4)" });
    try flow.expectNext("return 4", &.{"exit"});
}

test "a labeled block ends at its break" {
    var flow = try TestFlow.init(
        \\fn f(a: bool) void {
        \\    const x = blk: {
        \\        one();
        \\        if (a) break :blk 1;
        \\        two();
        \\        break :blk 2;
        \\    };
        \\    done: {
        \\        if (x == 1) break :done;
        \\        three();
        \\    }
        \\    four();
        \\}
    );
    defer flow.deinit();
    try flow.expectNext("entry", &.{"one()"});
    try flow.expectNext("a", &.{ "break :blk 1", "two()" });
    try flow.expectNext("two()", &.{"break :blk 2"});
    const decl =
        \\const x = blk: {
        \\        one();
        \\        if (a) break :blk 1;
        \\        two();
        \\        break :blk 2;
        \\    }
    ;
    try flow.expectNext("break :blk 1", &.{decl});
    try flow.expectNext("break :blk 2", &.{decl});
    try flow.expectNext("break :done", &.{"four()"});
    try flow.expectNext("three()", &.{"four()"});
}

test "and and or skip the right operand" {
    var flow = try TestFlow.init(
        \\fn f(a: bool) !void {
        \\    if (a and try b()) one();
        \\    two();
        \\}
    );
    defer flow.deinit();
    try flow.expectNext("a", &.{ "try b()", "a and try b()" });
    try flow.expectEdgeKind("a", "try b()", .branch_true);
    try flow.expectNext("a and try b()", &.{ "one()", "two()" });

    var other = try TestFlow.init("fn f(a: bool) !void { _ = a or try b(); }");
    defer other.deinit();
    try other.expectEdgeKind("a", "try b()", .branch_false);
}

test "a continue of a labeled switch enters the prong of its value" {
    var flow = try TestFlow.init(
        \\fn f(start: State) u8 {
        \\    const r = sw: switch (start) {
        \\        .a => { one(); continue :sw .b; },
        \\        .b => if (cond()) continue :sw next() else break :sw 7,
        \\        else => continue :sw .c,
        \\    };
        \\    return r;
        \\}
    );
    defer flow.deinit();
    try flow.expectNext("start", &.{ "one()", "cond()", "continue :sw .c" });
    try flow.expectNext("continue :sw .b", &.{"cond()"});
    try flow.expectNext("continue :sw .c", &.{"continue :sw .c"});
    try flow.expectNext("continue :sw next()", &.{"switch"});
    // The value is not the one of the switch, so this branch has no operand.
    try flow.expectNext("switch", &.{ "one()", "cond()", "continue :sw .c" });
    const text = "break :sw 7";
    try flow.expectEdgeKind("continue :sw next()", "switch", .loop_back);
    try std.testing.expect((try flow.find(text)) != null);
}

test "control does not get past code that never returns" {
    inline for (.{ "@panic(\"no\")", "die()", "std.process.exit(1)", "unreachable", "fatal(\"no\", .{})" }) |exit_code| {
        var flow = try TestFlow.init("const std = @import(\"std\");\nconst fatal = std.process.fatal;\n" ++
            "fn die() noreturn { unreachable; }\n" ++
            "fn f(a: ?u8) void { const x = a orelse " ++ exit_code ++ "; if (x == 1) { " ++ exit_code ++ "; one(); } two(); }");
        defer flow.deinit();
        try flow.expectAbsent("one()");
        try flow.expectNext("x == 1", &.{ exit_code, "two()" });
        try std.testing.expectError(error.AmbiguousNode, flow.find(exit_code));
        for (flow.cfg.nodes.items) |node| {
            if (!std.mem.eql(u8, (try flow.name(node)) orelse continue, exit_code)) continue;
            for (flow.cfg.edges.items) |edge| try std.testing.expect(edge.from != node.index);
        }
    }
}

test "a comptime block is one node with the jumps out of it" {
    var flow = try TestFlow.init(
        \\fn f(comptime a: bool) u8 {
        \\    comptime { if (a) return 1; one(); }
        \\    comptime { for (0..9) |_| break; }
        \\    comptime { return 2; }
        \\}
    );
    defer flow.deinit();
    try flow.expectAbsent("one()");
    try flow.expectAbsent("return 1");
    try flow.expectNext("comptime { if (a) return 1; one(); }", &.{ "exit", "comptime { for (0..9) |_| break; }" });
    try flow.expectNext("comptime { for (0..9) |_| break; }", &.{"comptime { return 2; }"});
    try flow.expectNext("comptime { return 2; }", &.{"exit"});
}

test "the operand of @TypeOf is not evaluated" {
    var flow = try TestFlow.init("fn f() void { const T = @TypeOf(try g()); _ = T; }");
    defer flow.deinit();
    try flow.expectNext("entry", &.{"const T = @TypeOf(try g())"});
}
