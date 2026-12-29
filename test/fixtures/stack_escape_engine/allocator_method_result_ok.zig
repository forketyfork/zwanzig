// EXPECT: none
// The result of an allocating method on `x.allocator()` is a pointer or a slice, so the address
// of a field or element reached through it lies in the memory the allocator hands out, not in
// the frame. That memory outlives the function unless it is a buffer of the function itself.

const std = @import("std");

const Node = struct { base: u32, next: ?*Node };

const Pool = struct {
    arena: std.heap.ArenaAllocator,

    fn fieldOfProviderField(self: *Pool) !*u32 {
        const n = try self.arena.allocator().create(Node);
        return &n.base;
    }

    fn resultOfProviderField(self: *Pool) !*Node {
        return self.arena.allocator().create(Node);
    }
};

var global_arena = std.heap.ArenaAllocator.init(std.heap.page_allocator);

fn fieldOverCallerBuffer(backing: []u8) *u32 {
    var fba = std.heap.FixedBufferAllocator.init(backing);
    const n = fba.allocator().create(Node) catch unreachable;
    return &n.base;
}

fn resultOverCallerBuffer(backing: []u8) *Node {
    var fba = std.heap.FixedBufferAllocator.init(backing);
    return fba.allocator().create(Node) catch unreachable;
}

fn elementOverCallerBuffer(backing: []u8) *u32 {
    var fba = std.heap.FixedBufferAllocator.init(backing);
    const nodes = fba.allocator().alloc(Node, 2) catch unreachable;
    return &nodes[1].base;
}

fn throughLocalAllocatorValue(backing: []u8) *u32 {
    var fba = std.heap.FixedBufferAllocator.init(backing);
    const a = fba.allocator();
    const n = a.create(Node) catch unreachable;
    return &n.base;
}

fn overHeapBuffer(gpa: std.mem.Allocator) !*u32 {
    const bytes = try gpa.alloc(u8, 64);
    var fba = std.heap.FixedBufferAllocator.init(bytes);
    const n = try fba.allocator().create(Node);
    return &n.base;
}

fn providerParameter(fba: *std.heap.FixedBufferAllocator) !*u32 {
    const n = try fba.allocator().create(Node);
    return &n.base;
}

fn globalProvider() !*u32 {
    const n = try global_arena.allocator().create(Node);
    return &n.base;
}

fn localArena(gpa: std.mem.Allocator) !*u32 {
    var arena = std.heap.ArenaAllocator.init(gpa);
    const n = try arena.allocator().create(Node);
    return &n.base;
}
