//! `switch`, also with a label that a `continue :label value` names.

const std = @import("std");
const flow = @import("flow.zig");
const ids = @import("../../ids.zig");
const normalizeName = @import("../../bindings.zig").normalizeName;

const Ast = std.zig.Ast;
const Cursor = flow.Cursor;
const Error = flow.Error;
const FlowBuilder = flow.FlowBuilder;
const CfgNodeId = ids.CfgNodeId;

/// The branch node has an edge to each prong. Several values and ranges of one prong share the edge.
pub fn addSwitch(self: *FlowBuilder, node: u32, at: Cursor) Error!?Cursor {
    const full = self.tree.switchFull(@enumFromInt(node));
    const condition = @intFromEnum(full.ast.condition);
    const condition_end = (try self.expression(condition, at)) orelse return null;
    var branch_ir = try self.irNode(.branch, node);
    branch_ir.operand_node = condition;
    const branch = try self.appendNode(condition_end, branch_ir);
    if (full.ast.cases.len == 0) return branch;

    const merge = try self.addMerge();
    const label_token = full.label_token orelse {
        for (full.ast.cases) |case_node| {
            try addProng(self, case_node, .{ .node = branch.node, .prong = @intFromEnum(case_node) }, merge);
        }
        return self.behind(merge);
    };

    // A `continue` can enter a prong before the prong is in the graph.
    var dispatch: Dispatch = .{ .node = node, .cases = full.ast.cases, .prongs = try self.allocator.alloc(CfgNodeId, full.ast.cases.len) };
    defer self.allocator.free(dispatch.prongs);
    for (full.ast.cases, dispatch.prongs) |case_node, *prong| {
        prong.* = try self.addMerge();
        try self.connect(.{ .node = branch.node, .prong = @intFromEnum(case_node) }, prong.*);
    }

    try self.pushTarget(.{ .label = self.labelName(label_token), .kind = .{ .@"switch" = &dispatch }, .exit = merge });
    defer self.popTarget();
    for (full.ast.cases, dispatch.prongs) |case_node, prong| try addProng(self, case_node, .{ .node = prong }, merge);
    return self.behind(merge);
}

fn addProng(self: *FlowBuilder, case_node: Ast.Node.Index, start: Cursor, merge: CfgNodeId) Error!void {
    const case = self.tree.fullSwitchCase(case_node) orelse unreachable;
    if (try self.statement(@intFromEnum(case.ast.target_expr), start)) |end| try self.connect(end, merge);
}

/// The prongs of a labeled switch, for the jumps of `continue :label value`.
pub const Dispatch = struct {
    /// The switch.
    node: u32,
    cases: []const Ast.Node.Index,
    /// The first node of each prong.
    prongs: []CfgNodeId,
    /// Chooses a prong for the value of a `continue`. It has no operand: the value is not the one
    /// of the switch.
    redispatch: ?CfgNodeId = null,

    pub fn addContinue(self: *Dispatch, builder: *FlowBuilder, from: Cursor, pending: usize, value: ?u32) Error!void {
        if (value) |value_node| {
            if (self.prongOf(builder.tree, value_node)) |prong| return builder.leave(from, pending, .{ .to = prong, .kind = .loop_back });
        }
        if (self.redispatch == null) {
            if (builder.comptime_block) |block_state| {
                // The nodes of the block go away again, so the jump enters the prongs directly.
                if (ids.cfgIndex(self.prongs[0]) < block_state.first_node) {
                    for (self.prongs) |prong| try builder.leave(from, pending, .{ .to = prong, .kind = .loop_back });
                    return;
                }
            }
            const branch = try builder.add(try builder.irNode(.branch, self.node));
            for (self.prongs) |prong| try builder.connect(.{ .node = branch }, prong);
            self.redispatch = branch;
        }
        try builder.leave(from, pending, .{ .to = self.redispatch orelse unreachable, .kind = .loop_back });
    }

    /// The prong for a literal, or null when the prongs do not tell.
    fn prongOf(self: *const Dispatch, tree: *const Ast, value: u32) ?CfgNodeId {
        if (intOf(tree, @enumFromInt(value))) |number| return self.prongOfInt(tree, number);
        if (tree.nodeTag(@enumFromInt(value)) != .enum_literal) return null;
        const name = normalizeName(tree.tokenSlice(tree.nodeMainToken(@enumFromInt(value))));

        var else_prong: ?CfgNodeId = null;
        for (self.cases, self.prongs) |case_node, prong| {
            const values = (tree.fullSwitchCase(case_node) orelse unreachable).ast.values;
            if (values.len == 0) else_prong = prong;
            for (values) |case_value| {
                // A named constant can have the value of the literal.
                if (tree.nodeTag(case_value) != .enum_literal) return null;
                if (std.mem.eql(u8, normalizeName(tree.tokenSlice(tree.nodeMainToken(case_value))), name)) return prong;
            }
        }
        return else_prong;
    }

    fn prongOfInt(self: *const Dispatch, tree: *const Ast, number: i128) ?CfgNodeId {
        var else_prong: ?CfgNodeId = null;
        for (self.cases, self.prongs) |case_node, prong| {
            const values = (tree.fullSwitchCase(case_node) orelse unreachable).ast.values;
            if (values.len == 0) else_prong = prong;
            for (values) |case_value| {
                const first, const last = if (tree.nodeTag(case_value) == .switch_range)
                    tree.nodeData(case_value).node_and_node
                else
                    .{ case_value, case_value };
                const min = intOf(tree, first) orelse return null;
                const max = intOf(tree, last) orelse return null;
                if (min <= number and number <= max) return prong;
            }
        }
        return else_prong;
    }

    fn intOf(tree: *const Ast, node: Ast.Node.Index) ?i128 {
        const text = tree.tokenSlice(tree.nodeMainToken(node));
        return switch (tree.nodeTag(node)) {
            .number_literal => switch (std.zig.parseNumberLiteral(text)) {
                .int => |number| number,
                .big_int, .float, .failure => null,
            },
            .char_literal => switch (std.zig.parseCharLiteral(text)) {
                .success => |code_point| code_point,
                .failure => null,
            },
            .negation => -(intOf(tree, tree.nodeData(node).node) orelse return null),
            .grouped_expression => intOf(tree, tree.nodeData(node).node_and_token[0]),
            else => null,
        };
    }
};
