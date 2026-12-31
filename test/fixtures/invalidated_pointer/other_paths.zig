const std = @import("std");
const Allocator = std.mem.Allocator;
const Ints = std.ArrayList(u32);
const Map = std.AutoHashMapUnmanaged(u32, u32);

fn getOrInsert(gpa: Allocator, map: *Map) !void {
    const existing = map.getPtr(1);
    const p = existing orelse blk: {
        try map.put(gpa, 1, 0);
        break :blk map.getPtr(1) orelse unreachable;
    };
    p.* += 1;
}

fn insertWhenMissing(gpa: Allocator, map: *Map) !void {
    const existing = map.getPtr(1);
    if (existing == null) try map.put(gpa, 1, 0);
    if (existing) |p| p.* += 1;
}

fn failedInIf(gpa: Allocator, list: *Ints) !void {
    const p = &list.items[0];
    if (list.append(gpa, 1)) |_| {
        return;
    } else |_| {
        p.* = 1;
    }
}

fn failedInParentheses(gpa: Allocator, list: *Ints) !void {
    const p = &list.items[0];
    (list.append(gpa, 1)) catch {
        p.* = 1;
        return;
    };
}

fn destructured(gpa: Allocator, list: *Ints) !void {
    var p = &list.items[0];
    var n: u32 = 0;
    try list.append(gpa, 1);
    p, n = .{ &list.items[0], 5 };
    p.* = n;
}

fn deferTakesItAgain(gpa: Allocator, list: *Ints) !void {
    var p = &list.items[0];
    defer {
        p = &list.items[0];
        p.* = 8;
    }
    try list.append(gpa, 1);
}

// The first `return` leaves before the growth.
fn deferOnTwoExits(gpa: Allocator, list: *Ints, c: bool) !void {
    const p = &list.items[0];
    defer p.* = 0;
    if (c) return;
    try list.append(gpa, 1);
}

fn capacityChecked(gpa: Allocator, list: *Ints) !void {
    const p = &list.items[0];
    if (list.capacity == list.items.len) return;
    try list.append(gpa, 1);
    p.* = 1;
}

fn reservedByAssignment(gpa: Allocator, pair: *struct { list: Ints }) !void {
    pair.list = try Ints.initCapacity(gpa, 10);
    try pair.list.append(gpa, 1);
    const p = &pair.list.items[0];
    try pair.list.append(gpa, 2);
    p.* = 1;
}

test "addresses are compared" {
    const gpa = std.testing.allocator;
    var list: Ints = .empty;
    defer list.deinit(gpa);
    try list.append(gpa, 1);
    const old = list.items.ptr;
    try list.append(gpa, 2);
    try std.testing.expectEqual(old, list.items.ptr);
}

// EXPECT: line=58 rule=invalidated-pointer severity=warning confidence=possible message=can have moved
