//! The order in which the engine goes through the nodes of a graph: all paths to a node come before
//! the code behind it, and all nodes of a loop come before the code behind the loop.

const std = @import("std");
const cfg_mod = @import("../../cfg.zig");
const ids = @import("../../ids.zig");
const Cfg = cfg_mod.Cfg;
const CfgEdge = cfg_mod.CfgEdge;
const CfgNodeId = ids.CfgNodeId;
const IrNode = cfg_mod.IrNode;

const Error = std.mem.Allocator.Error;

pub const FlowOrder = struct {
    /// The place of each node in the order.
    places: []u32,
    /// For the start of a loop, the place of the last node of the loop.
    loop_ends: []u32,
    /// Whether the function can return behind the node, or a loop can start again. Behind other nodes,
    /// the program ends, as in `if (bad) @panic("...");`.
    goes_on: []bool,
    outgoing: Edges,

    pub fn init(allocator: std.mem.Allocator, cfg: *const Cfg) Error!FlowOrder {
        var outgoing = try Edges.init(allocator, cfg, .from);
        errdefer outgoing.deinit(allocator);
        const places = try allocator.alloc(u32, cfg.nodes.items.len);
        errdefer allocator.free(places);
        const depths = try allocator.alloc(u32, places.len);
        defer allocator.free(depths);
        @memset(depths, 0);
        var loops = try Loops.init(allocator, cfg);
        defer loops.deinit();
        for (0..places.len) |node| {
            for (try loops.nodesFrom(@intCast(node))) |member| depths[member] += 1;
        }
        try assignPlaces(allocator, cfg, &outgoing, depths, places);

        const loop_ends = try allocator.dupe(u32, places);
        errdefer allocator.free(loop_ends);
        for (loop_ends, 0..) |*end, node| {
            for (try loops.nodesFrom(@intCast(node))) |member| end.* = @max(end.*, places[member]);
        }
        return .{ .places = places, .loop_ends = loop_ends, .goes_on = try nodesThatGoOn(allocator, cfg), .outgoing = outgoing };
    }

    pub fn deinit(self: *FlowOrder, allocator: std.mem.Allocator) void {
        self.outgoing.deinit(allocator);
        allocator.free(self.places);
        allocator.free(self.goes_on);
        allocator.free(self.loop_ends);
    }

    /// The end of the loop that starts at the node.
    pub fn loopEndOf(self: *const FlowOrder, node: CfgNodeId) u32 {
        return self.loop_ends[ids.cfgIndex(node)];
    }

    pub fn placeOf(self: *const FlowOrder, node: CfgNodeId) u32 {
        return self.places[ids.cfgIndex(node)];
    }
};

/// The edges of each node, in the order of the graph.
const Edges = struct {
    edges: []CfgEdge,
    /// The edges of node `n` start at `starts[n]` and end at `starts[n + 1]`.
    starts: []u32,

    const Side = enum { from, to };

    fn init(allocator: std.mem.Allocator, cfg: *const Cfg, side: Side) Error!Edges {
        const starts = try allocator.alloc(u32, cfg.nodes.items.len + 1);
        errdefer allocator.free(starts);
        @memset(starts, 0);
        for (cfg.edges.items) |edge| starts[nodeAt(edge, side) + 1] += 1;
        for (starts[1..], starts[0 .. starts.len - 1]) |*start, previous| start.* += previous;

        const edges = try allocator.alloc(CfgEdge, cfg.edges.items.len);
        errdefer allocator.free(edges);
        const next = try allocator.dupe(u32, starts);
        defer allocator.free(next);
        for (cfg.edges.items) |edge| {
            const slot = &next[nodeAt(edge, side)];
            edges[slot.*] = edge;
            slot.* += 1;
        }
        return .{ .edges = edges, .starts = starts };
    }

    fn deinit(self: *Edges, allocator: std.mem.Allocator) void {
        allocator.free(self.edges);
        allocator.free(self.starts);
    }

    fn nodeAt(edge: CfgEdge, side: Side) u32 {
        return ids.cfgIndex(switch (side) {
            .from => edge.from,
            .to => edge.to,
        });
    }

    pub fn of(self: *const Edges, node: CfgNodeId) []const CfgEdge {
        const index = ids.cfgIndex(node);
        return self.edges[self.starts[index]..self.starts[index + 1]];
    }
};

/// A topological order without the back edges. When several nodes could be next, the one in the
/// most loops is, so that a `break` does not lead out of a loop before its other nodes had a turn.
fn assignPlaces(allocator: std.mem.Allocator, cfg: *const Cfg, outgoing: *const Edges, depths: []const u32, places: []u32) Error!void {
    const waiting_for = try allocator.alloc(u32, places.len);
    defer allocator.free(waiting_for);
    @memset(waiting_for, 0);
    for (cfg.edges.items) |edge| {
        if (edge.kind != .loop_back) waiting_for[ids.cfgIndex(edge.to)] += 1;
    }

    const not_placed = std.math.maxInt(u32);
    @memset(places, not_placed);
    var ready: std.ArrayList(u32) = .empty;
    defer ready.deinit(allocator);
    for (waiting_for, 0..) |count, node| if (count == 0) try ready.append(allocator, @intCast(node));

    var next_place: u32 = 0;
    while (ready.items.len != 0) {
        var best: usize = 0;
        for (ready.items, 0..) |node, index| {
            if (depths[node] >= depths[ready.items[best]]) best = index;
        }
        const node = ready.orderedRemove(best);
        places[node] = next_place;
        next_place += 1;
        for (outgoing.of(ids.cfgId(node))) |edge| {
            if (edge.kind == .loop_back) continue;
            const target = ids.cfgIndex(edge.to);
            waiting_for[target] -= 1;
            if (waiting_for[target] == 0) try ready.append(allocator, target);
        }
    }
    // The builder makes no cycle without a back edge. In another graph, any place will do.
    for (places) |*place| if (place.* == not_placed) {
        place.* = next_place;
        next_place += 1;
    };
}

fn nodesThatGoOn(allocator: std.mem.Allocator, cfg: *const Cfg) Error![]bool {
    const goes_on = try allocator.alloc(bool, cfg.nodes.items.len);
    errdefer allocator.free(goes_on);
    @memset(goes_on, false);
    var incoming = try Edges.init(allocator, cfg, .to);
    defer incoming.deinit(allocator);

    var pending: std.ArrayList(u32) = .empty;
    defer pending.deinit(allocator);
    if (goes_on.len != 0) try pending.append(allocator, ids.cfgIndex(cfg.exit));
    for (cfg.edges.items) |edge| {
        if (edge.kind == .loop_back) try pending.append(allocator, ids.cfgIndex(edge.from));
    }
    while (pending.pop()) |node| {
        if (goes_on[node]) continue;
        goes_on[node] = true;
        for (incoming.of(ids.cfgId(node))) |edge| try pending.append(allocator, ids.cfgIndex(edge.from));
    }
    return goes_on;
}

/// Finds the nodes of the loops. A loop has the nodes that lead to its back edges.
const Loops = struct {
    allocator: std.mem.Allocator,
    incoming: Edges,
    /// The loop that saw each node last, by the node it starts at.
    seen_by: []u32,
    members: std.ArrayList(u32) = .empty,

    const no_loop = std.math.maxInt(u32);

    fn init(allocator: std.mem.Allocator, cfg: *const Cfg) Error!Loops {
        var incoming = try Edges.init(allocator, cfg, .to);
        errdefer incoming.deinit(allocator);
        return .{ .allocator = allocator, .incoming = incoming, .seen_by = try allocator.alloc(u32, cfg.nodes.items.len) };
    }

    fn deinit(self: *Loops) void {
        self.incoming.deinit(self.allocator);
        self.allocator.free(self.seen_by);
        self.members.deinit(self.allocator);
    }

    /// The nodes of the loop that starts at the node, or none. The slice is valid until the next call.
    /// A caller asks for the nodes in ascending order.
    fn nodesFrom(self: *Loops, start: u32) Error![]const u32 {
        if (start == 0) @memset(self.seen_by, no_loop);
        self.members.clearRetainingCapacity();
        for (self.incoming.of(ids.cfgId(start))) |edge| {
            if (edge.kind != .loop_back) continue;
            try self.add(start, start);
            try self.add(start, ids.cfgIndex(edge.from));
        }
        var next: usize = 1;
        while (next < self.members.items.len) : (next += 1) {
            for (self.incoming.of(ids.cfgId(self.members.items[next]))) |edge| try self.add(start, ids.cfgIndex(edge.from));
        }
        return self.members.items;
    }

    fn add(self: *Loops, start: u32, node: u32) Error!void {
        if (self.seen_by[node] == start) return;
        self.seen_by[node] = start;
        try self.members.append(self.allocator, node);
    }
};

const TestGraph = struct {
    cfg: Cfg,
    order: FlowOrder,

    fn init(node_count: u32, edges: []const struct { u32, u32, cfg_mod.EdgeKind }) !TestGraph {
        const allocator = std.testing.allocator;
        var cfg = Cfg.init(allocator);
        errdefer cfg.deinit();
        for (0..node_count) |_| _ = try cfg.addNode(IrNode.init(.nop));
        for (edges) |edge| try cfg.addEdgeWithKind(ids.cfgId(edge[0]), ids.cfgId(edge[1]), edge[2]);
        return .{ .order = try FlowOrder.init(allocator, &cfg), .cfg = cfg };
    }

    fn deinit(self: *TestGraph) void {
        self.order.deinit(std.testing.allocator);
        self.cfg.deinit();
    }

    fn expectOrder(self: *const TestGraph, expected: []const u32) !void {
        for (expected, 0..) |node, place| {
            try std.testing.expectEqual(@as(u32, @intCast(place)), self.order.placeOf(ids.cfgId(node)));
        }
    }
};

test "a join comes after all its paths" {
    var graph = try TestGraph.init(5, &.{
        .{ 0, 1, .branch_true }, .{ 0, 4, .branch_false }, .{ 1, 2, .normal }, .{ 2, 3, .normal }, .{ 4, 3, .normal },
    });
    defer graph.deinit();
    for ([_]u32{ 1, 2, 4 }) |node| {
        try std.testing.expect(graph.order.placeOf(ids.cfgId(node)) < graph.order.placeOf(ids.cfgId(3)));
    }
    try std.testing.expectEqual(@as(usize, 2), graph.order.outgoing.of(ids.cfgId(0)).len);
    try std.testing.expectEqual(@as(usize, 0), graph.order.outgoing.of(ids.cfgId(3)).len);
}

test "the code behind a loop comes after the rest of the loop" {
    // 0 is before the loop, 1 its start, 2 a branch with a break to 4, and 3 the rest of the body.
    var graph = try TestGraph.init(5, &.{
        .{ 0, 1, .normal }, .{ 1, 2, .branch_true }, .{ 2, 4, .jump }, .{ 2, 3, .branch_false }, .{ 3, 1, .loop_back },
    });
    defer graph.deinit();
    try graph.expectOrder(&.{ 0, 1, 2, 3, 4 });
    try std.testing.expectEqual(@as(u32, 3), graph.order.loopEndOf(ids.cfgId(1)));
    try std.testing.expectEqual(@as(u32, 4), graph.order.loopEndOf(ids.cfgId(4)));
}

test "an inner loop comes before the rest of the outer one" {
    // 1 starts the outer loop and 2 the inner one. 5 is behind the inner loop, and 6 behind both.
    var graph = try TestGraph.init(7, &.{
        .{ 0, 1, .normal },      .{ 1, 6, .loop_exit }, .{ 1, 2, .branch_true }, .{ 2, 5, .loop_exit },
        .{ 2, 3, .branch_true }, .{ 3, 2, .loop_back }, .{ 5, 1, .loop_back },   .{ 4, 6, .normal },
    });
    defer graph.deinit();
    const place = struct {
        fn of(order: *const FlowOrder, node: u32) u32 {
            return order.placeOf(ids.cfgId(node));
        }
    }.of;
    const order = &graph.order;
    try std.testing.expect(place(order, 1) < place(order, 2));
    try std.testing.expect(place(order, 2) < place(order, 3));
    try std.testing.expect(place(order, 3) < place(order, 5));
    try std.testing.expect(place(order, 5) < place(order, 6));
}

test "the program ends behind a node that leads to no exit and no loop" {
    // 1 returns, 2 does not. 3 and 4 are an endless loop.
    var graph = try TestGraph.init(5, &.{ .{ 0, 1, .normal }, .{ 0, 2, .normal }, .{ 0, 3, .normal }, .{ 3, 4, .normal }, .{ 4, 3, .loop_back } });
    defer graph.deinit();
    graph.cfg.exit = ids.cfgId(1);
    var order = try FlowOrder.init(std.testing.allocator, &graph.cfg);
    defer order.deinit(std.testing.allocator);
    try std.testing.expectEqualSlices(bool, &.{ true, true, false, true, true }, order.goes_on);
}

test "each node of a cycle without a back edge has a place" {
    var graph = try TestGraph.init(3, &.{ .{ 0, 1, .normal }, .{ 1, 2, .normal }, .{ 2, 1, .normal } });
    defer graph.deinit();
    try graph.expectOrder(&.{ 0, 1, 2 });
}
