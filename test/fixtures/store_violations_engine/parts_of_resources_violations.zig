const std = @import("std");
const Allocator = std.mem.Allocator;
// zwanzig-disable: unused-decl

const Node = struct {
    name: []u8,
    next: ?*Node,

    fn fill(_: *Node) void {}
};

fn elementTwice(allocator: Allocator, list: [][]u8) void {
    allocator.free(list[0]);
    allocator.free(list[0]);
}

fn wholeSliceTwice(allocator: Allocator) !void {
    const list = try allocator.alloc(u8, 4);
    allocator.free(list[0..]);
    allocator.free(list);
}

fn fieldTwice(allocator: Allocator, node: *Node) void {
    allocator.free(node.name);
    allocator.free(node.name);
}

fn useOfFreedElement(allocator: Allocator, list: [][]u8) u8 {
    allocator.free(list[0]);
    return list[0][0];
}

fn elementOfFreedSlice(allocator: Allocator) !u8 {
    const list = try allocator.alloc(u8, 4);
    allocator.free(list);
    return list[0];
}

fn fieldOfDestroyed(allocator: Allocator, node: *Node) []u8 {
    allocator.destroy(node);
    return node.name;
}

// CONFIG: {"use_widening": false}
// EXPECT: line=14 rule=store-violations-engine severity=error message=double-free
// EXPECT: line=20 rule=store-violations-engine severity=error message=double-free
// EXPECT: line=25 rule=store-violations-engine severity=error message=double-free
// EXPECT: line=30 rule=store-violations-engine severity=error message=use after free
// EXPECT: line=36 rule=store-violations-engine severity=error message=use after free
// EXPECT: line=41 rule=store-violations-engine severity=error message=use after free
