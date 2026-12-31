const std = @import("std");
const posix = std.posix;
const Allocator = std.mem.Allocator;
// zwanzig-disable: unused-decl, swallowed-error, empty-catch-engine

const Node = struct {
    name: []u8,
    ptr: *u8,
    fd: posix.fd_t,
    file: std.Io.File,
    x: u8,

    fn more(_: *Node) bool {
        return true;
    }
};

const Map = struct {
    fn remove(_: *Map, _: posix.fd_t) void {}
};

fn fill(_: *[]u8) !void {}

fn fieldNamedPtr(allocator: Allocator, node: *Node) void {
    allocator.destroy(node.ptr);
    allocator.destroy(node);
}

fn useAfterFieldNamedPtr(allocator: Allocator, node: *Node) u8 {
    allocator.destroy(node.ptr);
    return node.x;
}

fn deferredFieldNamedPtr(allocator: Allocator, node: *Node) void {
    defer allocator.destroy(node);
    allocator.destroy(node.ptr);
}

fn advancedSlice(allocator: Allocator, list: [][]u8) void {
    var rest = list;
    allocator.free(rest[0]);
    rest = rest[1..];
    allocator.free(rest[0]);
}

fn advancedPointer(allocator: Allocator, list: [*][]u8) void {
    var p = list;
    allocator.free(p[0]);
    p += 1;
    allocator.free(p[0]);
}

fn elementOfTail(allocator: Allocator, list: [][]u8) void {
    allocator.free(list[0]);
    allocator.free(list[1..][0]);
}

fn constantIndexInLoop(allocator: Allocator, list: [][]u8, n: usize) void {
    var k: usize = 0;
    while (k < n) : (k += 1) {
        const i = n - k - 1;
        allocator.free(list[i]);
    }
}

fn partsOfElementsInLoop(allocator: Allocator, nodes: []Node, lists: [][2][]u8, io: std.Io) void {
    var k: usize = 0;
    while (k < nodes.len) : (k += 1) {
        const i = k;
        posix.close(nodes[i].fd);
        nodes[i].file.close(io);
        allocator.free(nodes[i].name);
        allocator.free(lists[i][1]);
    }
}

fn otherIndexRefilled(allocator: Allocator, list: [][]u8, i: usize, j: usize, new: []u8) void {
    allocator.free(list[i]);
    list[j] = new;
    allocator.free(list[i]);
}

fn addressToRefill(allocator: Allocator, node: *Node) !void {
    allocator.free(node.name);
    try fill(&node.name);
    allocator.free(node.name);
}

fn addressOfFreedLocal(allocator: Allocator) !void {
    var buf = try allocator.alloc(u8, 1);
    allocator.free(buf);
    fill(&buf) catch return;
    allocator.free(buf);
}

fn closedDescriptorAsKey(node: *Node, map: *Map) void {
    posix.close(node.fd);
    map.remove(node.fd);
}

fn assignedHandle(io: std.Io, fd: posix.fd_t) void {
    var file: std.Io.File = undefined;
    file = .{ .handle = fd, .flags = .{ .nonblocking = false } };
    file.close(io);
}

fn pointerToElement(allocator: Allocator, i: usize) !*u8 {
    const p = try allocator.alloc(u8, 9);
    const b = &p[i];
    return b;
}

fn pointerToField(allocator: Allocator) !*u8 {
    const p = try allocator.create(Node);
    const b = &p.x;
    return b;
}

fn freedThroughPtr(allocator: Allocator, n: usize) !void {
    const buf = try allocator.alloc(u8, n);
    allocator.free(buf.ptr[0..n]);
}

fn callInCondition(allocator: Allocator, node: *Node) void {
    allocator.free(node.name);
    if (!node.more()) return;
    allocator.free(node.name);
}

fn callInLoopCondition(allocator: Allocator, node: *Node) void {
    allocator.free(node.name);
    while (node.more()) {
        allocator.free(node.name);
    }
}

fn reopenedInCondition(io: std.Io, node: *Node) void {
    node.file.close(io);
    if (!node.more()) return;
    node.file.close(io);
}

// CONFIG: {"use_widening": false}
// EXPECT: none
