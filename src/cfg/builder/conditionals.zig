//! Code that runs depending on a condition: `if`, `orelse`, `and` and `or`.

const flow = @import("flow.zig");

const Cursor = flow.Cursor;
const Error = flow.Error;
const FlowBuilder = flow.FlowBuilder;

pub fn addIf(self: *FlowBuilder, node: u32, at: Cursor) Error!?Cursor {
    const full = self.tree.fullIf(@enumFromInt(node)) orelse unreachable;
    const branch = (try addBranch(self, node, @intFromEnum(full.ast.cond_expr), at)) orelse return null;
    const merge = try self.addMerge();

    const then_end = try self.statement(@intFromEnum(full.ast.then_expr), .{ .node = branch.node, .kind = .branch_true });
    if (then_end) |end| try self.connect(end, merge);

    const else_start: Cursor = .{ .node = branch.node, .kind = .branch_false };
    const else_end = if (full.ast.else_expr.unwrap()) |else_node| try self.statement(@intFromEnum(else_node), else_start) else else_start;
    if (else_end) |end| try self.connect(end, merge);

    return self.behind(merge);
}

/// The branch takes the true edge when the left side is not null.
pub fn addOrelse(self: *FlowBuilder, node: u32, at: Cursor) Error!?Cursor {
    const lhs, const rhs = self.tree.nodeData(@enumFromInt(node)).node_and_node;
    const branch = (try addBranch(self, node, @intFromEnum(lhs), at)) orelse return null;
    const not_null: Cursor = .{ .node = branch.node, .kind = .branch_true };

    const rhs_end = (try self.statement(@intFromEnum(rhs), .{ .node = branch.node, .kind = .branch_false })) orelse return not_null;
    const merge = try self.addMerge();
    try self.connect(not_null, merge);
    try self.connect(rhs_end, merge);
    return self.behind(merge);
}

/// `and` and `or` evaluate the right side only when the left one does not decide the result.
pub fn addShortCircuit(self: *FlowBuilder, node: u32, at: Cursor) Error!?Cursor {
    const lhs, const rhs = self.tree.nodeData(@enumFromInt(node)).node_and_node;
    const branch = (try addBranch(self, node, @intFromEnum(lhs), at)) orelse return null;
    const is_and = self.tree.nodeTag(@enumFromInt(node)) == .bool_and;
    const decided: Cursor = .{ .node = branch.node, .kind = if (is_and) .branch_false else .branch_true };
    const undecided: Cursor = .{ .node = branch.node, .kind = if (is_and) .branch_true else .branch_false };

    const rhs_end = (try self.expression(@intFromEnum(rhs), undecided)) orelse return decided;
    const merge = try self.addMerge();
    try self.connect(decided, merge);
    try self.connect(rhs_end, merge);
    return self.behind(merge);
}

fn addBranch(self: *FlowBuilder, node: u32, condition: u32, at: Cursor) Error!?Cursor {
    const condition_end = (try self.expression(condition, at)) orelse return null;
    var branch = try self.irNode(.branch, node);
    branch.operand_node = condition;
    return try self.appendNode(condition_end, branch);
}
