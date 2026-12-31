//! `while` and `for`.

const std = @import("std");
const flow = @import("flow.zig");
const graph = @import("../graph.zig");
const ids = @import("../../ids.zig");
const literals = @import("../../engine/value.zig");

const Cursor = flow.Cursor;
const Error = flow.Error;
const FlowBuilder = flow.FlowBuilder;
const IrNode = graph.IrNode;
const CfgNodeId = ids.CfgNodeId;

/// The condition is true on the edge from the header to the body, and false on the `loop_exit`
/// edge. A `break` goes to the exit on its own edge, past the `else`.
pub fn addWhile(self: *FlowBuilder, node: u32, at: Cursor) Error!?Cursor {
    const full = self.tree.fullWhile(@enumFromInt(node)) orelse unreachable;
    const condition = @intFromEnum(full.ast.cond_expr);

    // The nodes of the condition run again in each iteration.
    const condition_start = if (self.hasFlow(condition)) try self.appendNode(at, IrNode.init(.nop)) else null;
    const condition_end = (try self.expression(condition, condition_start orelse at)) orelse return null;

    var header_ir = try self.irNode(.loop_header, node);
    header_ir.operand_node = condition;
    header_ir.operand2_node = condition;
    const header = try self.appendNode(condition_end, header_ir);

    const exit = try self.addMerge();
    // `while (true)` ends only with a jump.
    if (literals.evaluateBoolLiteral(self.tree, condition) != true) {
        try addNormalExit(self, header.node, full.ast.else_expr.unwrap(), exit);
    }

    const next_iteration: Cursor = .{ .node = (condition_start orelse header).node, .kind = .loop_back };
    if (full.ast.cont_expr.unwrap()) |cont_expr| {
        const cont_entry = try self.addMerge();
        const body_end = try addBody(self, full.label_token, @intFromEnum(full.ast.then_expr), header.node, exit, .{ .node = cont_entry, .kind = .jump });
        if (body_end) |end| try self.connect(end, cont_entry);
        if (self.behind(cont_entry)) |cont_start| {
            if (try self.statement(@intFromEnum(cont_expr), cont_start)) |end| try self.connectAs(end, next_iteration.node, next_iteration.kind);
        }
    } else {
        const body_end = try addBody(self, full.label_token, @intFromEnum(full.ast.then_expr), header.node, exit, next_iteration);
        if (body_end) |end| try self.connectAs(end, next_iteration.node, next_iteration.kind);
    }
    return self.behind(exit);
}

pub fn addFor(self: *FlowBuilder, node: u32, at: Cursor) Error!?Cursor {
    const full = self.tree.fullFor(@enumFromInt(node)) orelse unreachable;
    var inputs_end = at;
    for (full.ast.inputs) |input| inputs_end = (try self.expression(@intFromEnum(input), inputs_end)) orelse return null;

    const header = try self.append(inputs_end, .loop_header, node);
    const exit = try self.addMerge();
    try addNormalExit(self, header.node, full.ast.else_expr.unwrap(), exit);

    const next_iteration: Cursor = .{ .node = header.node, .kind = .loop_back };
    const body_end = try addBody(self, full.label_token, @intFromEnum(full.ast.then_expr), header.node, exit, next_iteration);
    if (body_end) |end| try self.connectAs(end, next_iteration.node, next_iteration.kind);
    return self.behind(exit);
}

/// `next` is where a `continue` goes, with the kind of its edge.
fn addBody(
    self: *FlowBuilder,
    label_token: ?std.zig.Ast.TokenIndex,
    body: u32,
    header: CfgNodeId,
    exit: CfgNodeId,
    next: Cursor,
) Error!?Cursor {
    const body_node = try self.append(.{ .node = header, .kind = .branch_true }, .loop_body, body);
    try self.targets.append(self.allocator, .{
        .label = if (label_token) |token| self.tree.tokenSlice(token) else null,
        .kind = .{ .loop = .{ .next = next.node, .kind = next.kind } },
        .exit = exit,
    });
    defer _ = self.targets.pop();
    return self.statement(body, body_node);
}

/// The loop ends without a `break`: the `else` runs. A `break` in the `else` leaves an outer loop.
fn addNormalExit(self: *FlowBuilder, header: CfgNodeId, else_expr: ?std.zig.Ast.Node.Index, exit: CfgNodeId) Error!void {
    const leave: Cursor = .{ .node = header, .kind = .loop_exit };
    const else_node = else_expr orelse return self.connect(leave, exit);
    const else_start = try self.append(leave, .block, @intFromEnum(else_node));
    if (try self.statement(@intFromEnum(else_node), else_start)) |end| try self.connect(end, exit);
}
