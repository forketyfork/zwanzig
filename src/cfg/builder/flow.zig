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
const compat = @import("../../compat.zig");
const normalizeName = @import("../../bindings.zig").normalizeName;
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

pub const Error = std.mem.Allocator.Error || error{ TokenOutsideOfFile, InvalidAst };

/// The point that control has reached: behind `node`. The next node attaches there with an edge
/// of `kind`. The functions of the builder return null where control does not get past the code.
pub const Cursor = struct {
    node: CfgNodeId,
    kind: EdgeKind = .normal,
    /// The case of a `switch` that the next edge enters.
    prong: ?u32 = null,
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
    /// How many deferred statements were pending where the construct starts. A jump to the target
    /// runs the later ones.
    pending: usize = 0,
};

/// Where a jump goes, behind the deferred statements that run on the way.
pub const Exit = struct {
    to: CfgNodeId,
    kind: EdgeKind,
    /// The function returns an error, so the `errdefer` statements run too.
    with_error: bool = false,
};

/// A `defer` or an `errdefer` whose block control has not left yet.
const Deferred = struct {
    body: u32,
    only_with_error: bool,
    /// The first node of each copy of the body, by the exit that it leads to. The jumps to one exit
    /// share a copy, so a function does not get one for each pair of a `defer` and a `try`.
    copies: std.ArrayList(struct { exit: Exit, first: CfgNodeId }) = .empty,
    /// The only copy, for all exits, when the statement is deep in other deferred code.
    shared: ?Copy = null,

    const Copy = struct { first: CfgNodeId, end: ?Cursor };
};

/// Deferred code in deferred code has a copy for each way out of each level. Below this many levels
/// there is one copy for all ways out, so that the graph does not double with each level.
const max_levels_with_copies = 2;

/// A block that the compiler runs, while its statements are added.
const ComptimeBlock = struct {
    first_node: usize,
    /// The jumps out of the block, with the number of deferred statements that stay pending.
    exits: std.ArrayList(struct { exit: Exit, pending: usize }) = .empty,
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
    /// How many of them are outside the innermost `catch` handler around the current code.
    targets_outside_handler: usize = 0,
    /// The deferred statements of the blocks around the current code, in the order of the code.
    pending: std.ArrayList(Deferred) = .empty,
    comptime_block: ?*ComptimeBlock = null,
    /// How many deferred bodies are around the current code.
    deferred_level: u32 = 0,
    /// For each node of the graph, whether an edge goes to it.
    reached: std.ArrayList(bool) = .empty,

    pub fn deinit(self: *FlowBuilder) void {
        self.targets.deinit(self.allocator);
        self.dropPending(0);
        self.pending.deinit(self.allocator);
        self.reached.deinit(self.allocator);
    }

    // The graph.

    pub fn add(self: *FlowBuilder, ir_node: IrNode) Error!CfgNodeId {
        try self.reached.append(self.allocator, false);
        const node = try self.cfg.addNode(ir_node);
        self.cfg.nodes.items[ids.cfgIndex(node)].is_deferred = self.deferred_level > 0;
        return node;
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
        if (from.prong) |prong| {
            try self.cfg.addProngEdge(from.node, to, prong);
        } else {
            try self.cfg.addEdgeWithKind(from.node, to, from.kind);
        }
        self.reached.items[ids.cfgIndex(to)] = true;
    }

    /// Connects the cursor with an edge of the given kind. A cursor that already asks for a kind,
    /// such as the `try_success` of a last `try`, gets a node in between, so that both stay.
    pub fn connectAs(self: *FlowBuilder, from: Cursor, to: CfgNodeId, kind: EdgeKind) Error!void {
        const node = if (from.kind == .normal and from.prong == null) from.node else (try self.appendNode(from, IrNode.init(.nop))).node;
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
                return self.comptimeBlock(child, at, try self.irNode(.expr, node));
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
            .@"defer" => {
                const body = @intFromEnum(tree.nodeData(@enumFromInt(node)).node);
                const end = try self.append(at, .defer_stmt, node);
                try self.pending.append(self.allocator, .{ .body = body, .only_with_error = false });
                return end;
            },
            .@"errdefer" => {
                const body = @intFromEnum(compat.errdeferData(tree.nodeData(@enumFromInt(node))).body_node);
                const end = try self.append(at, .errdefer_stmt, node);
                try self.pending.append(self.allocator, .{ .body = body, .only_with_error = true });
                return end;
            },
            .@"return" => {
                const operands_end = (try self.operands(node, at)) orelse return null;
                const ret = try self.append(operands_end, .ret, node);
                try self.leave(ret, 0, .{ .to = self.cfg.exit, .kind = .jump });
                // The graph does not know whether the value is an error.
                const has_errdefer = for (self.pending.items) |deferred| {
                    if (deferred.only_with_error) break true;
                } else false;
                if (has_errdefer) try self.leave(ret, 0, .{ .to = self.cfg.exit, .kind = .errdefer_edge, .with_error = true });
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
            .assign_destructure => {
                // The targets are evaluated before the value.
                const full = tree.assignDestructure(@enumFromInt(node));
                var targets_end = at;
                for (full.ast.variables) |variable| targets_end = (try self.expression(@intFromEnum(variable), targets_end)) orelse return null;
                const value_end = (try self.expression(@intFromEnum(full.ast.value_expr), targets_end)) orelse return null;
                return try self.append(value_end, .expr, node);
            },
            .bool_and, .bool_or => {
                const value_end = (try self.expression(node, at)) orelse return null;
                return try self.append(value_end, .expr, node);
            },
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
        try self.pushTarget(.{ .label = label, .kind = .block, .exit = exit });
        defer self.popTarget();
        if (try self.sequence(statements, at)) |end| try self.connect(end, exit);
        return self.behind(exit);
    }

    /// The statements of a block. The ones behind a statement that control does not get past are
    /// left out of the graph. At the end, the `defer` statements of the block run.
    fn sequence(self: *FlowBuilder, statements: []const Ast.Node.Index, start: Cursor) Error!?Cursor {
        const outer = self.pending.items.len;
        defer self.dropPending(outer);
        var at = start;
        for (statements) |node| at = (try self.statement(@intFromEnum(node), at)) orelse return null;

        var index = self.pending.items.len;
        while (index > outer) {
            index -= 1;
            const deferred = &self.pending.items[index];
            if (deferred.only_with_error) continue;
            if (self.deferred_level < max_levels_with_copies) {
                at = (try self.deferredBody(deferred.body, at)) orelse return null;
                continue;
            }
            const copy = try self.sharedCopy(deferred);
            try self.connect(at, copy.first);
            at = copy.end orelse return null;
        }
        return at;
    }

    // Deferred statements.

    fn dropPending(self: *FlowBuilder, count: usize) void {
        for (self.pending.items[count..]) |*deferred| deferred.copies.deinit(self.allocator);
        self.pending.shrinkRetainingCapacity(count);
    }

    /// Connects a jump with its exit. On the way it runs the deferred statements of the blocks that
    /// it leaves, all but the first `pending` ones.
    pub fn leave(self: *FlowBuilder, from: Cursor, pending: usize, exit: Exit) Error!void {
        if (self.comptime_block) |block_state| {
            if (ids.cfgIndex(exit.to) < block_state.first_node) {
                return block_state.exits.append(self.allocator, .{ .exit = exit, .pending = pending });
            }
        }
        const copy = (try self.deferredCopy(self.pending.items.len, pending, exit)) orelse return self.connectAs(from, exit.to, exit.kind);
        // Only the last edge goes back to the loop.
        try self.connectAs(from, copy, if (exit.kind == .loop_back) .jump else exit.kind);
    }

    /// The first node of the code that runs the deferred statements from `count` down to `outer`
    /// and then goes to the exit. Null when there is none to run.
    fn deferredCopy(self: *FlowBuilder, count: usize, outer: usize, exit: Exit) Error!?CfgNodeId {
        var index = count;
        while (index > outer) {
            index -= 1;
            const deferred = &self.pending.items[index];
            if (deferred.only_with_error and !exit.with_error) continue;
            for (deferred.copies.items) |copy| {
                if (std.meta.eql(copy.exit, exit)) return copy.first;
            }
            const copy = if (self.deferred_level < max_levels_with_copies) try self.newCopy(deferred) else try self.sharedCopy(deferred);
            try deferred.copies.append(self.allocator, .{ .exit = exit, .first = copy.first });
            if (copy.end) |end| {
                if (try self.deferredCopy(index, outer, exit)) |next| {
                    try self.connect(end, next);
                } else try self.connectAs(end, exit.to, exit.kind);
            }
            return copy.first;
        }
        return null;
    }

    fn newCopy(self: *FlowBuilder, deferred: *const Deferred) Error!Deferred.Copy {
        const first = try self.addMerge();
        return .{ .first = first, .end = try self.deferredBody(deferred.body, .{ .node = first }) };
    }

    fn sharedCopy(self: *FlowBuilder, deferred: *Deferred) Error!Deferred.Copy {
        if (deferred.shared == null) deferred.shared = try self.newCopy(deferred);
        return deferred.shared.?;
    }

    /// The compiler rejects a jump out of the body, so the body does not see the code around it.
    fn deferredBody(self: *FlowBuilder, body: u32, at: Cursor) Error!?Cursor {
        const targets = self.targets;
        const pending = self.pending;
        const targets_outside_handler = self.targets_outside_handler;
        const deferred_level = self.deferred_level;
        self.targets = .empty;
        self.targets_outside_handler = 0;
        self.pending = .empty;
        self.deferred_level += 1;
        defer {
            self.targets.deinit(self.allocator);
            self.dropPending(0);
            self.pending.deinit(self.allocator);
            self.targets = targets;
            self.targets_outside_handler = targets_outside_handler;
            self.pending = pending;
            self.deferred_level = deferred_level;
        }
        return self.statement(body, at);
    }

    /// A block that the compiler runs has no run-time states, so the graph has no nodes for its
    /// statements. The jumps out of it, such as a `return`, start at one node for the whole block:
    /// `own_node`, or for a block that is a part of an expression a node without code. The latter
    /// is left out when control always goes on behind the block.
    fn comptimeBlock(self: *FlowBuilder, node: u32, at: Cursor, own_node: ?IrNode) Error!?Cursor {
        const first_edge = self.cfg.edges.items.len;
        const outer_block = self.comptime_block;
        var this_block: ComptimeBlock = .{ .first_node = self.cfg.nodes.items.len };
        defer this_block.exits.deinit(self.allocator);
        self.comptime_block = &this_block;
        const result = self.block(node, at);
        self.comptime_block = outer_block;
        const end = try result;

        self.cfg.edges.shrinkRetainingCapacity(first_edge);
        self.cfg.truncateNodes(this_block.first_node);
        self.reached.shrinkRetainingCapacity(this_block.first_node);

        if (own_node == null and end != null and this_block.exits.items.len == 0) return at;
        const from = try self.appendNode(at, own_node orelse IrNode.init(.nop));
        for (this_block.exits.items) |jump_out| try self.leave(from, jump_out.pending, jump_out.exit);
        return if (end == null) null else from;
    }

    fn blockLabel(self: *const FlowBuilder, node: u32) ?[]const u8 {
        const brace = self.tree.nodeMainToken(@enumFromInt(node));
        if (brace < 2 or self.tree.tokenTag(brace - 1) != .colon or self.tree.tokenTag(brace - 2) != .identifier) return null;
        return self.labelName(brace - 2);
    }

    pub fn labelName(self: *const FlowBuilder, token: ?Ast.TokenIndex) ?[]const u8 {
        return normalizeName(self.tree.tokenSlice(token orelse return null));
    }

    pub fn pushTarget(self: *FlowBuilder, target: JumpTarget) Error!void {
        try self.targets.append(self.allocator, target);
        self.targets.items[self.targets.items.len - 1].pending = self.pending.items.len;
    }

    pub fn popTarget(self: *FlowBuilder) void {
        _ = self.targets.pop();
    }

    /// `break` and `continue`, with or without a label and a value.
    fn jump(self: *FlowBuilder, node: u32, at: Cursor) Error!?Cursor {
        const tree = self.tree;
        const opt_label, const opt_value = tree.nodeData(@enumFromInt(node)).opt_token_and_opt_node;
        const operands_end = (try self.operands(node, at)) orelse return null;
        const jump_end = try self.append(operands_end, .expr, node);

        // The compiler rejects a jump without a target. The path ends there.
        const target_index = self.findTarget(self.labelName(opt_label.unwrap())) orelse return null;
        const target = self.targets.items[target_index];
        // A jump out of a handler ends the handling of the error, as the end of the handler does.
        const from = if (target_index < self.targets_outside_handler)
            try self.appendNode(.{ .node = jump_end.node, .kind = .catch_success }, IrNode.init(.nop))
        else
            jump_end;
        if (tree.nodeTag(@enumFromInt(node)) == .@"break") {
            try self.leave(from, target.pending, .{ .to = target.exit, .kind = .jump });
            return null;
        }
        switch (target.kind) {
            .block => {},
            .loop => |loop| try self.leave(from, target.pending, .{ .to = loop.next, .kind = loop.kind }),
            .@"switch" => |dispatch| try dispatch.addContinue(self, from, target.pending, if (opt_value.unwrap()) |value| @intFromEnum(value) else null),
        }
        return null;
    }

    /// The index of the construct with the label, or of the innermost loop for a jump without one.
    fn findTarget(self: *const FlowBuilder, label: ?[]const u8) ?usize {
        var index = self.targets.items.len;
        while (index > 0) {
            index -= 1;
            const target = self.targets.items[index];
            if (label) |name| {
                if (std.mem.eql(u8, target.label orelse continue, name)) return index;
            } else if (target.kind == .loop) return index;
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
                return self.comptimeBlock(child, at, null);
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

    /// Checks the kinds of all the edges behind `code`, in the order of the graph.
    fn expectBranchKinds(self: *TestFlow, code: []const u8, expected: []const EdgeKind) !void {
        const from = (try self.find(code)) orelse return error.NoSuchNode;
        var actual: std.ArrayList(EdgeKind) = .empty;
        defer actual.deinit(allocator);
        for (self.cfg.edges.items) |edge| {
            if (edge.from == from) try actual.append(allocator, edge.kind);
        }
        std.mem.sort(EdgeKind, actual.items, {}, struct {
            fn lessThan(_: void, a: EdgeKind, b: EdgeKind) bool {
                return @intFromEnum(a) < @intFromEnum(b);
            }
        }.lessThan);
        for (expected) |kind| try std.testing.expect(std.mem.indexOfScalar(EdgeKind, actual.items, kind) != null);
        try std.testing.expectEqual(expected.len, actual.items.len);
    }

    /// Follows the edge of `kind` behind `code`, and checks what runs from there on. No code on this
    /// way may have a choice.
    fn expectWayOut(self: *TestFlow, code: []const u8, kind: EdgeKind, expected: []const []const u8) !void {
        const start = (try self.find(code)) orelse return error.NoSuchNode;
        var actual: std.ArrayList([]const u8) = .empty;
        defer actual.deinit(allocator);
        var node = start;
        var steps: usize = 0;
        while (node != self.cfg.exit and actual.items.len <= expected.len) : (steps += 1) {
            if (steps > self.cfg.nodeCount()) return error.EndlessWay;
            var next: ?CfgNodeId = null;
            for (self.cfg.edges.items) |edge| {
                if (edge.from != node or (node == start and edge.kind != kind)) continue;
                if (next != null) return error.WayWithAChoice;
                next = edge.to;
            }
            node = next orelse break;
            if (try self.name(self.cfg.nodes.items[ids.cfgIndex(node)])) |name_of_node| try actual.append(allocator, name_of_node);
            if (actual.items.len == expected.len) break;
        }
        const matches = actual.items.len == expected.len and for (actual.items, expected) |got, wanted| {
            if (!std.mem.eql(u8, got, wanted)) break false;
        } else true;
        if (matches) return;
        std.debug.print("after {s} ({t}):", .{ code, kind });
        for (actual.items) |got| std.debug.print(" [{s}]", .{got});
        std.debug.print("\n", .{});
        return error.TestExpectedEqual;
    }

    fn countNodes(self: *TestFlow, code: []const u8) !usize {
        var count: usize = 0;
        for (self.cfg.nodes.items) |node| {
            if (std.mem.eql(u8, (try self.name(node)) orelse continue, code)) count += 1;
        }
        return count;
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
    try flow.expectBranchKinds("a", &.{ .branch_true, .branch_false });
    try flow.expectNext("a and try b()", &.{ "one()", "two()" });

    var other = try TestFlow.init("fn f(a: bool) !void { _ = a or try b(); }");
    defer other.deinit();
    try other.expectEdgeKind("a", "try b()", .branch_false);
    try other.expectBranchKinds("a", &.{ .branch_false, .branch_true });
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

test "a continue of a labeled switch with a number enters the prong of the number" {
    var flow = try TestFlow.init(
        \\fn f(start: u32) void {
        \\    sw: switch (start) {
        \\        0 => { zero(); continue :sw 7; },
        \\        1, 5...9 => { range(); continue :sw 'a'; },
        \\        0x61 => { letter(); continue :sw 20; },
        \\        else => other(),
        \\    }
        \\}
    );
    defer flow.deinit();
    try flow.expectNext("continue :sw 7", &.{"range()"});
    try flow.expectNext("continue :sw 'a'", &.{"letter()"});
    try flow.expectNext("continue :sw 20", &.{"other()"});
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

test "a break in the continue expression leaves the loop" {
    var flow = try TestFlow.init(
        \\fn f(a: bool) void {
        \\    while (a) {
        \\        while (true) : (step() orelse break) one();
        \\        two();
        \\    }
        \\    three();
        \\}
    );
    defer flow.deinit();
    try flow.expectNext("one()", &.{"step()"});
    try flow.expectNext("break", &.{"two()"});
}

test "a break in the else of a loop can name the loop" {
    var flow = try TestFlow.init(
        \\fn f(a: bool, items: []u8) void {
        \\    first: while (a) { if (b()) break :first; } else { break :first; }
        \\    one();
        \\    second: for (items) |_| { if (c()) break :second; } else { if (d()) break :second; two(); }
        \\    three();
        \\}
    );
    defer flow.deinit();
    for ([_]struct { []const u8, []const u8 }{ .{ "break :first", "one()" }, .{ "break :second", "three()" } }) |case| {
        const jump_code, const next = case;
        const target = (try flow.find(next)) orelse return error.NoSuchNode;
        var count: usize = 0;
        for (flow.cfg.nodes.items) |node| {
            if (!std.mem.eql(u8, (try flow.name(node)) orelse continue, jump_code)) continue;
            count += 1;
            const visited = try TestFlow.allocator.alloc(bool, flow.cfg.nodeCount());
            defer TestFlow.allocator.free(visited);
            @memset(visited, false);
            var actual: std.ArrayList([]const u8) = .empty;
            defer actual.deinit(TestFlow.allocator);
            try flow.collectNext(node.index, visited, &actual);
            try std.testing.expectEqual(1, actual.items.len);
            try std.testing.expect(visited[ids.cfgIndex(target)]);
        }
        try std.testing.expectEqual(2, count);
    }
}

test "a quoted name is the same label or value as the plain one" {
    var flow = try TestFlow.init(
        \\fn f(start: State) void {
        \\    @"outer": while (true) { if (a()) break :outer; one(); }
        \\    sw: switch (start) {
        \\        .a => continue :sw .@"b",
        \\        .b => two(),
        \\        else => three(),
        \\    }
        \\}
    );
    defer flow.deinit();
    try flow.expectNext("break :outer", &.{"start"});
    try flow.expectNext("continue :sw .@\"b\"", &.{"two()"});
}

test "and and or skip the right operand also as the value of a prong" {
    var flow = try TestFlow.init(
        \\fn f(k: u8, a: bool) !bool {
        \\    return switch (k) {
        \\        0 => a and try b(),
        \\        else => false,
        \\    };
        \\}
    );
    defer flow.deinit();
    try flow.expectNext("a", &.{ "try b()", "a and try b()" });
}

test "a jump out of a comptime block in an expression does not start at the statement before" {
    var flow = try TestFlow.init(
        \\fn f(comptime a: bool) void {
        \\    outer: {
        \\        one();
        \\        const x = comptime blk: { if (a) break :outer; break :blk 1; };
        \\        two(x);
        \\    }
        \\    three();
        \\}
    );
    defer flow.deinit();
    const call = (try flow.find("one()")) orelse return error.NoSuchNode;
    var edge_count: usize = 0;
    for (flow.cfg.edges.items) |edge| {
        if (edge.from == call) edge_count += 1;
    }
    try std.testing.expectEqual(1, edge_count);
    try flow.expectNext("one()", &.{ "three()", "const x = comptime blk: { if (a) break :outer; break :blk 1; }" });
}

test "nodeOf finds the code that evaluates an expression" {
    var flow = try TestFlow.init(
        \\fn f(n: ?u8, k: u8) u8 {
        \\    const x = (n orelse blk: { one(k + 1); break :blk k + 2; }) + (k + 3);
        \\    defer { two(k + 4); }
        \\    comptime { three(k + 5); }
        \\    sw: switch (k + 6) { 0 => continue :sw k + 7, else => {} }
        \\    return x;
        \\    four(k + 8);
        \\}
    );
    defer flow.deinit();
    const tree = try flow.source.ast();
    const parent_map = try ast_walk.buildParentMap(TestFlow.allocator, tree);
    defer TestFlow.allocator.free(parent_map);

    for ([_]struct { []const u8, ?[]const u8 }{
        .{ "k + 1", "one(k + 1)" },
        .{ "k + 2", "break :blk k + 2" },
        .{ "k + 3", "const x = (n orelse blk: { one(k + 1); break :blk k + 2; }) + (k + 3)" },
        .{ "k + 4", "two(k + 4)" },
        .{ "k + 5", null },
        // The first branch of the switch, not the one for the values of `continue`.
        .{ "k + 6", "k + 6" },
        .{ "k + 7", "continue :sw k + 7" },
        .{ "k + 8", null },
    }) |case| {
        const code, const expected = case;
        const site: u32 = for (0..tree.nodes.len) |node| {
            if (std.mem.eql(u8, tree.getNodeSource(@enumFromInt(node)), code)) break @intCast(node);
        } else return error.NoSuchNode;
        const found = flow.cfg.nodeOf(tree, parent_map, site);
        const actual = if (found) |node| try flow.name(flow.cfg.nodes.items[ids.cfgIndex(node)]) else null;
        if (expected) |wanted| {
            try std.testing.expectEqualStrings(wanted, actual orelse return error.NoSuchNode);
        } else try std.testing.expectEqual(null, actual);
    }
}

test "a jump out of a handler ends the handling, and a jump inside it does not" {
    var flow = try TestFlow.init(
        \\fn f() void {
        \\    while (a()) {
        \\        b() catch {
        \\            while (c()) { if (d()) break; }
        \\            continue;
        \\        };
        \\    }
        \\}
    );
    defer flow.deinit();
    try flow.expectBranchKinds("break", &.{.jump});
    try flow.expectBranchKinds("continue", &.{.catch_success});
    try flow.expectNext("continue", &.{"a()"});
}

test "the targets of a destructuring come before the value" {
    var flow = try TestFlow.init("fn f(items: []u8) !void { var x: u8 = 0; items[a() orelse return], x = .{ try b(), 2 }; }");
    defer flow.deinit();
    try flow.expectNext("var x: u8 = 0", &.{"a()"});
    try flow.expectNext("a()", &.{ "return", "try b()" });
}

test "a call that never returns ends the statement that it is an operand of" {
    var flow = try TestFlow.init("fn die() noreturn { unreachable; }\nfn f() void { one(die()); two(); }");
    defer flow.deinit();
    try flow.expectNext("entry", &.{"die()"});
    try flow.expectNext("die()", &.{});
    try flow.expectAbsent("one(die())");
}

test "a continue with a value that a named constant can have enters every prong" {
    var flow = try TestFlow.init(
        \\fn f(start: State) void {
        \\    sw: switch (start) {
        \\        .a => continue :sw .b,
        \\        State.other => one(),
        \\        else => two(),
        \\    }
        \\}
    );
    defer flow.deinit();
    try flow.expectNext("continue :sw .b", &.{"switch"});
}

test "a comptime block that continues a labeled switch leaves no edge to a removed node" {
    var flow = try TestFlow.init(
        \\fn f(start: State, comptime a: bool) void {
        \\    sw: switch (start) {
        \\        .a => {
        \\            comptime { if (a) continue :sw next(); }
        \\            continue :sw other();
        \\        },
        \\        else => one(),
        \\    }
        \\}
    );
    defer flow.deinit();
    for (flow.cfg.edges.items) |edge| {
        try std.testing.expect(ids.cfgIndex(edge.from) < flow.cfg.nodeCount());
        try std.testing.expect(ids.cfgIndex(edge.to) < flow.cfg.nodeCount());
    }
    try flow.expectNext("continue :sw other()", &.{"switch"});
}

test "nodeOf takes the statement of a loop body and the right side of an and" {
    var flow = try TestFlow.init(
        \\fn f(m: ?u8, k: u8, c: bool) !void {
        \\    var total: u8 = 0;
        \\    while (c) total += k + 1 + (m orelse break);
        \\    _ = c and k + 2 == try g();
        \\}
    );
    defer flow.deinit();
    const tree = try flow.source.ast();
    const parent_map = try ast_walk.buildParentMap(TestFlow.allocator, tree);
    defer TestFlow.allocator.free(parent_map);
    for ([_]struct { []const u8, []const u8 }{
        .{ "k + 1", "total += k + 1 + (m orelse break)" },
        .{ "k + 2", "k + 2 == try g()" },
    }) |case| {
        const site: u32 = for (0..tree.nodes.len) |node| {
            if (std.mem.eql(u8, tree.getNodeSource(@enumFromInt(node)), case[0])) break @intCast(node);
        } else return error.NoSuchNode;
        const found = flow.cfg.nodeOf(tree, parent_map, site) orelse return error.NoSuchNode;
        try std.testing.expectEqual(flow.cfg.nodes.items[ids.cfgIndex(found)].ir_node.tag, .expr);
        try std.testing.expectEqualStrings(case[1], (try flow.name(flow.cfg.nodes.items[ids.cfgIndex(found)])) orelse return error.NoSuchNode);
    }
}

test "the builder reports each failed allocation and leaks nothing" {
    const code: [:0]const u8 =
        \\fn die() noreturn { unreachable; }
        \\fn f(a: ?u8, b: bool, k: enum { x, y, z }, items: []u8) !u8 {
        \\    const r = outer: while (b) : (try next()) {
        \\        for (items, 0..) |i, n| { if (i == n) continue :outer; if (b) break :outer 1; } else { defer next(); }
        \\        const v = sw: switch (k) { .x => continue :sw .y, .y => continue :sw key(), .z => a orelse die() };
        \\        const w = blk: { errdefer next(); if (b and try g()) break :blk g() catch |e| switch (e) { error.A => 1, else => return e }; break :blk v; };
        \\        _ = comptime z: { if (b) break :z 1; break :outer 3; };
        \\        const p, var q: u8 = .{ try g(), a orelse break w };
        \\        q += p;
        \\    } else 4;
        \\    return r;
        \\}
    ;
    const build = struct {
        fn run(allocator: std.mem.Allocator) !void {
            var source = Source.init(allocator, "test.zig", code);
            defer source.deinit();
            const root_decls = (try source.ast()).rootDecls();
            var builder = TestFlow.CfgBuilder.init(allocator);
            var cfg = (try builder.buildFromFn(&source, ids.astId(@intFromEnum(root_decls[root_decls.len - 1])))) orelse return error.TestUnexpectedResult;
            cfg.deinit();
        }
    }.run;
    try std.testing.checkAllAllocationFailures(std.testing.allocator, build, .{});
}

test "the end of a block runs its defers in reverse order" {
    var flow = try TestFlow.init(
        \\fn f() !void {
        \\    {
        \\        defer a();
        \\        errdefer never();
        \\        defer { b(); c(); }
        \\        one();
        \\    }
        \\    two();
        \\}
    );
    defer flow.deinit();
    try flow.expectWayOut("one()", .normal, &.{ "b()", "c()", "a()", "two()", "exit" });
    try flow.expectAbsent("never()");
}

test "each way out of a block runs the defers that are pending there" {
    var flow = try TestFlow.init(
        \\fn f(items: []u8) !u8 {
        \\    defer a();
        \\    errdefer b();
        \\    for (items) |item| {
        \\        if (item == 0) continue;
        \\        defer c();
        \\        errdefer d();
        \\        if (item == 1) break;
        \\        if (item == 2) return 2;
        \\        try e();
        \\        defer g();
        \\        if (item == 3) { defer h(); continue; }
        \\        one();
        \\    }
        \\    return 0;
        \\}
    );
    defer flow.deinit();
    try flow.expectWayOut("break", .jump, &.{ "c()", "return 0" });
    try flow.expectWayOut("return 2", .jump, &.{ "c()", "a()", "exit" });
    try flow.expectWayOut("return 2", .errdefer_edge, &.{ "d()", "c()", "b()", "a()", "exit" });
    try flow.expectWayOut("return 0", .jump, &.{ "a()", "exit" });
    try flow.expectWayOut("return 0", .errdefer_edge, &.{ "b()", "a()", "exit" });
    try flow.expectWayOut("try e()", .try_error, &.{ "d()", "c()", "b()", "a()", "exit" });
    try flow.expectWayOut("one()", .normal, &.{ "g()", "c()", "for" });
}

test "a continue runs no errdefer, and the defers before the continue expression" {
    var flow = try TestFlow.init(
        \\fn f(more: bool) !void {
        \\    while (more) : (step()) {
        \\        defer a();
        \\        errdefer never();
        \\        if (skip()) continue;
        \\        one();
        \\    }
        \\}
    );
    defer flow.deinit();
    try flow.expectWayOut("continue", .jump, &.{ "a()", "step()", "more" });
    try flow.expectWayOut("one()", .normal, &.{ "a()", "step()", "more" });
    try flow.expectAbsent("never()");
}

test "a labeled jump runs the defers of all the blocks that it leaves" {
    var flow = try TestFlow.init(
        \\fn f(x: State) void {
        \\    defer a();
        \\    outer: {
        \\        defer b();
        \\        while (more()) {
        \\            defer c();
        \\            if (stop()) break :outer;
        \\        }
        \\    }
        \\    sw: switch (x) {
        \\        .one => { defer d(); continue :sw .two; },
        \\        .two => two(),
        \\        else => {},
        \\    }
        \\}
    );
    defer flow.deinit();
    try flow.expectWayOut("break :outer", .jump, &.{ "c()", "b()", "x" });
    try flow.expectWayOut("continue :sw .two", .jump, &.{ "d()", "two()", "a()", "exit" });
}

test "the jumps to one exit share the nodes of a deferred body" {
    var flow = try TestFlow.init(
        \\fn f() !void {
        \\    defer a();
        \\    try b();
        \\    try c();
        \\    try d();
        \\    if (stop()) return;
        \\    if (late()) return;
        \\}
    );
    defer flow.deinit();
    // One for the errors, one for the returns, and one for the end of the function.
    try std.testing.expectEqual(3, try flow.countNodes("a()"));
}

test "a deferred body can have control flow of its own" {
    var flow = try TestFlow.init(
        \\fn f(file: ?File) void {
        \\    defer {
        \\        defer last();
        \\        while (more()) { if (stop()) break; }
        \\        if (file) |open| open.close();
        \\    }
        \\    one();
        \\}
    );
    defer flow.deinit();
    try flow.expectNext("one()", &.{"defer last()"});
    try flow.expectNext("defer last()", &.{"more()"});
    try flow.expectNext("break", &.{"file"});
    try flow.expectNext("file", &.{ "open.close()", "last()" });
    try flow.expectNext("last()", &.{"exit"});
}

test "a call that never returns runs no defer, and a deferred one ends the way" {
    var flow = try TestFlow.init(
        \\fn f(a: bool) void {
        \\    defer one();
        \\    if (a) @panic("no");
        \\    defer std.process.exit(1);
        \\}
        \\const std = @import("std");
        \\fn g(a: bool) void {
        \\    defer one();
        \\    if (a) @panic("no");
        \\    defer std.process.exit(1);
        \\    two();
        \\}
    );
    defer flow.deinit();
    try flow.expectNext("@panic(\"no\")", &.{});
    try flow.expectNext("two()", &.{"std.process.exit(1)"});
    try flow.expectNext("std.process.exit(1)", &.{});
    try flow.expectAbsent("one()");
}

test "a jump out of a comptime block runs the pending defers" {
    var flow = try TestFlow.init(
        \\fn f(comptime skip: bool) void {
        \\    while (more()) {
        \\        defer a();
        \\        comptime { if (skip) break; }
        \\        one();
        \\    }
        \\    two();
        \\}
    );
    defer flow.deinit();
    try flow.expectWayOut("comptime { if (skip) break; }", .jump, &.{ "a()", "two()" });
}

test "nodeOf gives a node of a deferred body, and hasSameCode finds the others" {
    var flow = try TestFlow.init(
        \\fn f(k: u8) !void {
        \\    defer { a(k + 1); }
        \\    try b();
        \\}
    );
    defer flow.deinit();
    const tree = try flow.source.ast();
    const parent_map = try ast_walk.buildParentMap(TestFlow.allocator, tree);
    defer TestFlow.allocator.free(parent_map);
    const site: u32 = for (0..tree.nodes.len) |node| {
        if (std.mem.eql(u8, tree.getNodeSource(@enumFromInt(node)), "k + 1")) break @intCast(node);
    } else return error.NoSuchNode;
    const first = flow.cfg.nodeOf(tree, parent_map, site) orelse return error.NoSuchNode;
    var count: usize = 0;
    for (flow.cfg.nodes.items) |node| {
        if (flow.cfg.hasSameCode(node.index, first)) count += 1;
    }
    try std.testing.expectEqual(2, count);
}

test "deferred code in deferred code does not double the graph with each level" {
    const levels = 12;
    var code: std.ArrayList(u8) = .empty;
    defer code.deinit(TestFlow.allocator);
    try code.appendSlice(TestFlow.allocator, "fn f() void { ");
    for (0..levels) |level| try code.print(TestFlow.allocator, "defer l{d}: {{ ", .{level});
    try code.appendSlice(TestFlow.allocator, "a(); ");
    for (0..levels) |level| try code.print(TestFlow.allocator, "if (cond()) break :l{d}; }} ", .{levels - 1 - level});
    try code.appendSlice(TestFlow.allocator, "}");
    const text = try code.toOwnedSliceSentinel(TestFlow.allocator, 0);
    defer TestFlow.allocator.free(text);

    var flow = try TestFlow.init(text);
    defer flow.deinit();
    try std.testing.expect(flow.cfg.nodeCount() < 100 * levels);
}
