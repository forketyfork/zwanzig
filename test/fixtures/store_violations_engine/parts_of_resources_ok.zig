const std = @import("std");
const Allocator = std.mem.Allocator;
// zwanzig-disable: unused-decl

const Node = struct {
    name: []u8,
    next: ?*Node,

    fn fill(_: *Node) void {}
};

fn elementThenSlice(allocator: Allocator, s: []const u8) !void {
    const list = try allocator.alloc([]u8, 1);
    list[0] = try allocator.dupe(u8, s);
    allocator.free(list[0]);
    allocator.free(list);
}

fn elementOnError(allocator: Allocator, s: []const u8) ![][]u8 {
    const list = try allocator.alloc([]u8, 2);
    errdefer allocator.free(list);
    list[0] = try allocator.dupe(u8, s);
    errdefer allocator.free(list[0]);
    list[1] = try allocator.dupe(u8, s);
    return list;
}

fn elementsInErrdefer(allocator: Allocator, n: usize, len: usize) ![][*]u8 {
    const next = try allocator.alloc([*]u8, n);
    errdefer allocator.free(next);
    var i: usize = 0;
    errdefer while (i > 0) : (i -= 1) {
        allocator.free(next[i - 1][0..len]);
    };
    while (i < n) : (i += 1) {
        next[i] = (try allocator.alloc(u8, len)).ptr;
    }
    return next;
}

fn twoElements(allocator: Allocator, list: [][]u8) void {
    allocator.free(list[0]);
    allocator.free(list[1]);
    allocator.free(list);
}

fn unknownIndices(allocator: Allocator, list: [][]u8, i: usize, j: usize) void {
    allocator.free(list[i]);
    allocator.free(list[j]);
    allocator.free(list);
}

fn elementsInLoop(allocator: Allocator, list: [][]u8) void {
    for (list) |item| allocator.free(item);
    allocator.free(list);
}

fn pointeeThenPointer(allocator: Allocator, s: []const u8) !void {
    const p = try allocator.create([]u8);
    p.* = try allocator.dupe(u8, s);
    allocator.free(p.*);
    allocator.destroy(p);
}

fn fieldThenPointer(allocator: Allocator, s: []const u8) !void {
    const p = try allocator.create(Node);
    p.name = try allocator.dupe(u8, s);
    allocator.free(p.name);
    allocator.destroy(p);
}

fn elementThroughLocal(allocator: Allocator, list: [][]u8) void {
    const first = list[0];
    allocator.free(first);
    allocator.free(list);
}

fn refilledElement(allocator: Allocator, list: [][]u8, s: []const u8) !void {
    allocator.free(list[0]);
    list[0] = try allocator.dupe(u8, s);
    allocator.free(list[0]);
}

fn refilledField(allocator: Allocator, node: *Node) void {
    allocator.free(node.name);
    node.name = &.{};
    allocator.free(node.name);
}

fn fieldRefilledByMethod(allocator: Allocator, node: *Node) void {
    allocator.free(node.name);
    node.fill();
    allocator.free(node.name);
}

fn elementOfReassignedSlice(allocator: Allocator, a: [][]u8, b: [][]u8) void {
    var cur = a;
    allocator.free(cur[0]);
    cur = b;
    allocator.free(cur[0]);
}

fn elementOfLoopCapture(allocator: Allocator, lists: [][][]u8) void {
    for (lists) |list| {
        allocator.free(list[0]);
        allocator.free(list);
    }
}

fn optionalElements(allocator: Allocator, list: []?[]u8) void {
    if (list[0]) |x| allocator.free(x);
    if (list[1]) |x| allocator.free(x);
    allocator.free(list);
}

fn linkedList(allocator: Allocator, head: ?*Node) void {
    var cur = head;
    while (cur) |node| {
        cur = node.next;
        allocator.free(node.name);
        allocator.destroy(node);
    }
}

fn swappedField(allocator: Allocator, node: *Node, new: []u8) void {
    const old = node.name;
    node.name = new;
    allocator.free(old);
    allocator.free(node.name);
}

fn refill(node: *Node) void {
    node.name = &.{};
}

fn fieldRefilledByFunction(allocator: Allocator, node: *Node) void {
    allocator.free(node.name);
    refill(node);
    allocator.free(node.name);
}

fn fieldsOfElements(allocator: Allocator, nodes: []Node) void {
    allocator.free(nodes[0].name);
    allocator.free(nodes[1].name);
}

fn unknownElementRefilled(allocator: Allocator, list: [][]u8, i: usize, new: []u8) void {
    allocator.free(list[0]);
    list[i] = new;
    allocator.free(list[0]);
}

fn pointeeReplaced(allocator: Allocator, node: *Node, new: Node) void {
    allocator.free(node.name);
    node.* = new;
    allocator.free(node.name);
}

fn fieldsOfResults(allocator: Allocator) void {
    allocator.free(first().name);
    allocator.free(second().name);
}

fn first() *Node {
    return &nodes_storage[0];
}

fn second() *Node {
    return &nodes_storage[1];
}

var nodes_storage: [2]Node = undefined;

fn descriptors(pipe: [2]std.Io.File, io: std.Io) void {
    pipe[0].close(io);
    pipe[1].close(io);
}

// CONFIG: {"use_widening": false}
// EXPECT: none
