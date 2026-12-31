const std = @import("std");
const Allocator = std.mem.Allocator;
// zwanzig-disable: unused-decl

const Node = struct { name: []u8 };

fn fieldOfPointer(allocator: Allocator) void {
    const node = allocator.create(Node) catch unreachable;
    node.name = allocator.alloc(u8, 4) catch unreachable;
    allocator.destroy(node);
}

// The engine does not follow a resource below a pointee or an element, so these two are silent.

fn fieldOfPointee(allocator: Allocator) void {
    const node = allocator.create(Node) catch unreachable;
    node.*.name = allocator.alloc(u8, 4) catch unreachable;
    allocator.destroy(node);
}

fn fieldOfElement(allocator: Allocator) void {
    const nodes = allocator.alloc(Node, 2) catch unreachable;
    nodes[1].name = allocator.alloc(u8, 4) catch unreachable;
    allocator.free(nodes);
}

fn openedIntoField(allocator: Allocator, io: std.Io, dir: std.Io.Dir) void {
    const holder = allocator.create(Holder) catch unreachable;
    holder.file = dir.openFile(io, "a", .{}) catch unreachable;
    allocator.destroy(holder);
}

const Holder = struct { file: std.Io.File };

// CONFIG: {"use_widening": false}
// EXPECT: line=9 rule=store-violations-engine severity=error message=resource leak
// EXPECT: line=29 rule=store-violations-engine severity=error message=resource leak
