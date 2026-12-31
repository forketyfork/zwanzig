const std = @import("std");
const Allocator = std.mem.Allocator;
const Node = struct { value: u32, grid: [4]u32, next: ?*Node, name: []u8 };
const Ints = std.ArrayList(u32);
const Pair = struct { a: Ints, b: Ints };

fn twoLists(gpa: Allocator, pair: *Pair) !void {
    const pa = &pair.a.items[0];
    const pb = &pair.b.items[0];
    try pair.a.append(gpa, 1);
    pb.* = 1;
    pa.* = 1;
}

fn localAlias(gpa: Allocator, pair: *Pair) !void {
    const list = &pair.a;
    const p = &list.items[0];
    try pair.a.append(gpa, 1);
    p.* = 1;
}

fn reserved(gpa: Allocator, list: *Ints) !void {
    try list.ensureUnusedCapacity(gpa, 2);
    const p = &list.items[0];
    list.appendAssumeCapacity(1);
    try list.append(gpa, 1);
    p.* = 1;
}

fn reservedLate(gpa: Allocator, list: *Ints) !void {
    const p = &list.items[0];
    try list.ensureUnusedCapacity(gpa, 2);
    p.* = 1;
}

fn escapes(gpa: Allocator, list: *Ints) !void {
    const p = &list.items[0];
    try list.append(gpa, 1);
    fill(list);
    p.* = 1;
}

fn readOnly(gpa: Allocator, list: *Ints) !void {
    const p = &list.items[0];
    try list.append(gpa, 1);
    look(list.*);
    p.* = 1;
}

fn managed(list: *std.array_list.Managed(u32)) !void {
    const p = &list.items[0];
    try list.append(1);
    p.* = 1;
}

fn multiArray(gpa: Allocator, list: *std.MultiArrayList(Node)) !void {
    const values = list.items(.value);
    try list.append(gpa, undefined);
    values[0] = 1;
}

fn unknownContainer(gpa: Allocator, list: anytype) !void {
    const p = &list.items[0];
    try list.append(gpa, 1);
    p.* = 1;
}

fn fill(list: *Ints) void {
    _ = list;
}

fn look(list: Ints) void {
    _ = list;
}

// EXPECT: line=12 rule=invalidated-pointer severity=warning confidence=definite message=can have moved
// EXPECT: line=19 rule=invalidated-pointer severity=warning confidence=definite message=can have moved
// EXPECT: line=33 rule=invalidated-pointer severity=warning confidence=definite message=can have moved
// EXPECT: line=47 rule=invalidated-pointer severity=warning confidence=definite message=can have moved
// EXPECT: line=53 rule=invalidated-pointer severity=warning confidence=definite message=can have moved
// EXPECT: line=59 rule=invalidated-pointer severity=warning confidence=definite message=can have moved
