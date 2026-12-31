const std = @import("std");
const Allocator = std.mem.Allocator;
const Node = struct { value: u32, grid: [4]u32, next: ?*Node, name: []u8 };
const List = std.ArrayList(Node);
const Ints = std.ArrayList(u32);

fn append(gpa: Allocator, list: *Ints) !u32 {
    const p = &list.items[0];
    try list.append(gpa, 2);
    return p.*;
}

fn again(gpa: Allocator, list: *Ints) !u32 {
    var p = &list.items[0];
    try list.append(gpa, 2);
    p = &list.items[0];
    return p.*;
}

fn slices(gpa: Allocator, list: *Ints) !u32 {
    const items = list.items;
    const tail = items[1..];
    try list.appendSlice(gpa, &.{ 1, 2 });
    const n = items.len;
    return tail[0] + @as(u32, @intCast(n));
}

fn copies(gpa: Allocator, list: *List) !u32 {
    const v = list.items[0].value;
    const next = list.items[0].next;
    const name = list.items[0].name;
    try list.append(gpa, undefined);
    return v + next.?.value + name[0];
}

fn insideElement(gpa: Allocator, list: *List) !void {
    const cell = &list.items[0].grid[1];
    const row = list.items[0].grid[0..];
    try list.append(gpa, undefined);
    cell.* = 1;
    row[0] = 2;
}

fn throughPointer(gpa: Allocator, list: *std.ArrayList(*Node)) !void {
    const value = &list.items[0].value;
    try list.append(gpa, undefined);
    value.* = 1;
}

fn assumed(list: *Ints) void {
    const p = &list.items[0];
    list.appendAssumeCapacity(1);
    p.* = 1;
}

fn addOne(gpa: Allocator, list: *Ints) !void {
    const a = try list.addOne(gpa);
    const b = try list.addOne(gpa);
    b.* = 1;
    a.* = 1;
}

fn ownSlice(gpa: Allocator, list: *Ints) !void {
    try list.appendSlice(gpa, list.items[0..2]);
}

fn returned(gpa: Allocator, list: *Ints) !*u32 {
    const p = &list.items[0];
    try list.append(gpa, 1);
    return p;
}

fn compared(gpa: Allocator, list: *Ints) !bool {
    const p = &list.items[0];
    try list.append(gpa, 1);
    return p == &list.items[0];
}

fn argumentsFirst(gpa: Allocator, list: *Ints) !void {
    const p = &list.items[0];
    try list.append(gpa, p.*);
}

fn sameStatement(gpa: Allocator, list: *Ints) !void {
    const p = &list.items[0];
    sum(try list.addOne(gpa), p.*);
}

// `orderedRemove` keeps the memory: the pointer is valid and shows the next element.
fn shifted(list: *Ints) u32 {
    const p = &list.items[0];
    _ = list.orderedRemove(0);
    return p.*;
}

fn sum(a: *u32, b: u32) void {
    a.* = b;
}

// EXPECT: line=10 rule=invalidated-pointer severity=warning confidence=definite message=can have moved
// EXPECT: line=25 rule=invalidated-pointer severity=warning confidence=definite message=can have moved
// EXPECT: line=40 rule=invalidated-pointer severity=warning confidence=definite message=can have moved
// EXPECT: line=41 rule=invalidated-pointer severity=warning confidence=definite message=can have moved
// EXPECT: line=60 rule=invalidated-pointer severity=warning confidence=definite message=can have moved
// EXPECT: line=64 rule=invalidated-pointer severity=warning confidence=definite message=copies from its own
// EXPECT: line=70 rule=invalidated-pointer severity=warning confidence=definite message=can have moved
// EXPECT: line=86 rule=invalidated-pointer severity=warning confidence=definite message=can have moved
