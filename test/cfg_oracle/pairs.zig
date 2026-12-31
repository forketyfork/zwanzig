//! Which event can follow which, as a set of pairs.

const std = @import("std");
const cfg_mod = @import("zwanzig").cfg;
const events = @import("events.zig");

const Ast = std.zig.Ast;
const Node = Ast.Node.Index;
const Cfg = cfg_mod.Cfg;

pub const Pairs = struct {
    /// One more than the greatest number of an event.
    event_count: usize,
    set: std.DynamicBitSetUnmanaged,

    pub fn init(arena: std.mem.Allocator, event_count: usize) std.mem.Allocator.Error!Pairs {
        return .{ .event_count = event_count, .set = try .initEmpty(arena, event_count * event_count) };
    }

    pub fn add(self: *Pairs, first: u32, second: u32) void {
        self.set.set(first * self.event_count + second);
    }

    pub fn addTrace(self: *Pairs, trace: []const u32) void {
        var previous = events.start;
        for (trace) |event| {
            self.add(previous, event);
            previous = event;
        }
    }

    /// The pairs of `self` that `other` does not have.
    pub fn without(self: *const Pairs, arena: std.mem.Allocator, other: *const Pairs) std.mem.Allocator.Error![]const [2]u32 {
        var result: std.ArrayList([2]u32) = .empty;
        var iterator = self.set.iterator(.{});
        while (iterator.next()) |index| {
            if (other.set.isSet(index)) continue;
            try result.append(arena, .{ @intCast(index / self.event_count), @intCast(index % self.event_count) });
        }
        return result.items;
    }

    /// Whether a run got to the event.
    pub fn has(self: *const Pairs, event: u32) bool {
        for (0..self.event_count) |previous| {
            if (self.set.isSet(previous * self.event_count + event)) return true;
        }
        return event == events.start;
    }

    /// The pairs of the graph: a path goes from the first event to the second, and has no node
    /// of another event.
    pub fn addGraph(self: *Pairs, arena: std.mem.Allocator, tree: *const Ast, cfg: *const Cfg) std.mem.Allocator.Error!void {
        const node_events = try arena.alloc(?u32, cfg.nodes.items.len);
        for (cfg.nodes.items, node_events) |node, *event| event.* = eventOf(tree, node.ir_node);

        const visited = try arena.alloc(bool, node_events.len);
        var pending: std.ArrayList(usize) = .empty;
        for (node_events, 0..) |maybe_first, index| {
            const first = maybe_first orelse continue;
            @memset(visited, false);
            try pending.append(arena, index);
            while (pending.pop()) |from| {
                for (cfg.edges.items) |edge| {
                    const to = @intFromEnum(edge.to);
                    if (@intFromEnum(edge.from) != from or visited[to]) continue;
                    visited[to] = true;
                    if (node_events[to]) |second| self.add(first, second) else try pending.append(arena, to);
                }
            }
        }
    }
};

/// The event that runs at a node: the call that is the whole condition, operand or value there.
/// The other nodes, such as the one of `x = (optInt(3) orelse break)`, have none.
fn eventOf(tree: *const Ast, ir_node: cfg_mod.IrNode) ?u32 {
    switch (ir_node.tag) {
        .fn_entry => return events.start,
        .fn_exit => return events.end,
        .nop, .block, .loop_body => return null,
        .branch, .loop_header => return eventIn(tree, @enumFromInt(ir_node.operand_node orelse return null)),
        .try_expr => return eventIn(tree, tree.nodeData(@enumFromInt(ir_node.ast_node orelse unreachable)).node),
        .catch_expr => return eventIn(tree, tree.nodeData(@enumFromInt(ir_node.ast_node orelse unreachable)).node_and_node[0]),
        .ret, .var_decl, .assign, .call, .expr, .defer_stmt, .errdefer_stmt, .unreachable_stmt => {},
    }
    const node: Node = @enumFromInt(ir_node.ast_node orelse unreachable);
    const data = tree.nodeData(node);
    const value = switch (tree.nodeTag(node)) {
        .assign, .assign_add_wrap => data.node_and_node[1],
        .@"return" => data.opt_node.unwrap() orelse return null,
        .@"break", .@"continue" => data.opt_token_and_opt_node[1].unwrap() orelse return null,
        .simple_var_decl, .local_var_decl => (tree.fullVarDecl(node) orelse unreachable).ast.init_node.unwrap() orelse return null,
        else => node,
    };
    return eventIn(tree, value);
}

fn eventIn(tree: *const Ast, node: Node) ?u32 {
    if (tree.nodeTag(node) == .grouped_expression) return eventIn(tree, tree.nodeData(node).node_and_token[0]);
    var buffer: [1]Node = undefined;
    const call = tree.fullCall(&buffer, node) orelse return null;
    if (std.meta.stringToEnum(events.Function, tree.getNodeSource(call.ast.fn_expr)) == null) return null;
    return std.fmt.parseInt(u32, tree.getNodeSource(call.ast.params[0]), 10) catch null;
}

/// One more than the greatest number of an event in a function.
pub fn eventCount(tree: *const Ast) usize {
    var count: usize = events.end + 1;
    for (0..tree.nodes.len) |index| {
        if (eventIn(tree, @enumFromInt(index))) |event| count = @max(count, event + 1);
    }
    return count;
}
