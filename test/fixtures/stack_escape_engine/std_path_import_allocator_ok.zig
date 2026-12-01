// EXPECT: none
// Files of the standard library import it as "std.zig". An `Allocator` declared through that
// import is recognized, so memory from its `create` is on the heap.
const std = @import("std.zig");
const Allocator = std.mem.Allocator;
const Build = @This();

graph: *Graph,

pub const Graph = struct {
    arena: Allocator,
};

const TopLevel = struct { id: u32 };

pub fn step(b: *Build) *u32 {
    const graph = b.graph;
    const arena = graph.arena;
    const info = arena.create(TopLevel) catch @panic("OOM");
    return &info.id;
}
