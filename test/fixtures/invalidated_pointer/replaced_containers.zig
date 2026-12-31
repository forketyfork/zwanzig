const std = @import("std");
const Allocator = std.mem.Allocator;
const Ints = std.ArrayList(u32);
const Map = std.AutoHashMapUnmanaged(u32, u32);
const Pair = struct { a: Ints, b: Ints };
const Node = struct { list: Ints = .empty, next: ?*Node = null };

// The name means another container after an assignment, and the old memory stays where it is.
fn drained(gpa: Allocator, pair: *Pair) !void {
    const old = pair.a.items;
    pair.a = .empty;
    for (old) |x| try pair.a.append(gpa, x);
    gpa.free(old);
}

fn itemsReplaced(gpa: Allocator, list: *Ints, buf: []u32) !u32 {
    const p = &list.items[0];
    list.items = buf;
    try list.append(gpa, 1);
    return p.*;
}

fn switched(gpa: Allocator, pair: *Pair) !u32 {
    var current: *Ints = &pair.a;
    const p = &current.items[0];
    current = &pair.b;
    try current.append(gpa, 1);
    return p.*;
}

fn previousNode(gpa: Allocator, nodes: []*Node) !void {
    var previous: ?*u32 = null;
    for (nodes) |node| {
        const new = try node.list.addOne(gpa);
        if (previous) |p| p.* = 1;
        previous = new;
    }
}

fn declaredInLoop(arena: Allocator, n: usize) ![]u32 {
    var best: []u32 = &.{};
    for (0..n) |i| {
        var list: Ints = .empty;
        try list.append(arena, @intCast(i));
        if (best.len == 0 or best[0] < list.items[0]) best = list.items;
    }
    return best;
}

fn moved(gpa: Allocator, map: *Map) !u32 {
    const p = map.getPtr(1) orelse return 0;
    var old = map.move();
    defer old.deinit(gpa);
    try map.put(gpa, 1, 1);
    return p.*;
}

fn owned(gpa: Allocator, list: *Ints) ![]u32 {
    const p = &list.items[0];
    const result = try list.toOwnedSlice(gpa);
    try list.append(gpa, 1);
    p.* = 2;
    return result;
}

// A pointer that was stale before stays stale.
fn tooLate(gpa: Allocator, list: *Ints) !u32 {
    const p = &list.items[0];
    try list.append(gpa, 1);
    list.* = .empty;
    try list.append(gpa, 2);
    return p.*;
}

// EXPECT: line=72 rule=invalidated-pointer severity=warning confidence=definite message=can have moved
