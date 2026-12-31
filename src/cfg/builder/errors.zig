//! `try` and `catch`.

const flow = @import("flow.zig");
const TypeInfo = @import("../../type_context.zig").TypeInfo;
const IrTag = @import("../graph.zig").IrTag;

const Cursor = flow.Cursor;
const Error = flow.Error;
const FlowBuilder = flow.FlowBuilder;

/// An error leaves the function, and runs the deferred statements on the way.
pub fn addTry(self: *FlowBuilder, node: u32, at: Cursor) Error!?Cursor {
    const operand = self.tree.nodeData(@enumFromInt(node)).node;
    const operand_end = (try self.expression(@intFromEnum(operand), at)) orelse return null;
    const try_end = try appendErrorUnion(self, .try_expr, node, operand_end);
    try self.leave(try_end, 0, .{ .to = self.cfg.exit, .kind = .try_error, .with_error = true });
    return .{ .node = try_end.node, .kind = .try_success };
}

/// An error runs the handler, which gives the value of the expression or leaves.
pub fn addCatch(self: *FlowBuilder, node: u32, at: Cursor) Error!?Cursor {
    const operand, const handler = self.tree.nodeData(@enumFromInt(node)).node_and_node;
    const operand_end = (try self.expression(@intFromEnum(operand), at)) orelse return null;
    const catch_end = try appendErrorUnion(self, .catch_expr, node, operand_end);

    const merge = try self.addMerge();
    try self.connect(.{ .node = catch_end.node, .kind = .catch_success }, merge);

    const outer_handler = self.targets_outside_handler;
    self.targets_outside_handler = self.targets.items.len;
    defer self.targets_outside_handler = outer_handler;
    const handler_start: Cursor = .{ .node = catch_end.node, .kind = .catch_error };
    if (try self.statement(@intFromEnum(handler), handler_start)) |handler_end| {
        if (handler_end.node == catch_end.node) {
            // `catch {}` has no node of its own.
            try self.connect(handler_end, merge);
        } else {
            try self.connectAs(handler_end, merge, .catch_success);
        }
    }
    return self.behind(merge);
}

fn appendErrorUnion(self: *FlowBuilder, tag: IrTag, node: u32, at: Cursor) Error!Cursor {
    return self.appendNode(at, (try self.irNode(tag, node)).withType(TypeInfo.initErrorUnion()));
}
