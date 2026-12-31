const std = @import("std");
const Allocator = std.mem.Allocator;
const Ints = std.ArrayList(u32);
const Map = std.AutoHashMapUnmanaged(u32, u32);
const Row = struct { grid: [4]u32 };

fn order(_: void, a: u32, b: u32) std.math.Order {
    return std.math.order(a, b);
}

// What is stored in the variable itself stays readable.
fn storedInTheVariable(gpa: Allocator, rows: *std.ArrayList(Row), table: *std.MultiArrayList(Row), map: *Map) !usize {
    const grid = &rows.items[0].grid;
    const slices = table.slice();
    var it = map.iterator();
    _ = it.next();
    try rows.append(gpa, undefined);
    try table.append(gpa, undefined);
    try map.put(gpa, 1, 1);
    return grid.len + slices.len + it.index;
}

// The iterators of a queue and a deque give copies.
fn iteratorsOfCopies(gpa: Allocator, queue: *std.PriorityQueue(u32, void, order), deque: *std.Deque(u32)) !u32 {
    var queue_it = queue.iterator();
    const a = queue_it.next().?;
    var deque_it = deque.iterator();
    const b = deque_it.next().?;
    try queue.ensureUnusedCapacity(gpa, 1);
    try deque.pushBack(gpa, 1);
    return a + b;
}

fn valueIterator(gpa: Allocator, map: *Map) !void {
    var it = map.valueIterator();
    const value = it.next().?;
    try map.put(gpa, 1, 1);
    value.* = 1;
}

fn unwrappedAfterGrowth(gpa: Allocator, map: *Map) !void {
    const old = map.getPtr(1);
    try map.put(gpa, 2, 2);
    const p = old orelse return;
    p.* = 1;
}

fn growsOnlyWhenNull(gpa: Allocator, map: *Map) !void {
    const old = map.getPtr(1);
    if (old == null) try map.put(gpa, 1, 1);
    const p = old orelse map.getPtr(1).?;
    p.* = 1;
}

fn pointsElsewhereOnOnePath(gpa: Allocator, list: *Ints, other: *u32, c: bool) !void {
    var p = other;
    if (c) p = &list.items[0];
    try list.append(gpa, 1);
    p.* = 1;
}

fn replacedOnOnePath(gpa: Allocator, list: *Ints, c: bool) !void {
    const p = &list.items[0];
    if (c) list.* = .empty;
    try list.append(gpa, 1);
    p.* = 1;
}

fn otherContainerAsAlternative(gpa: Allocator, list: *Ints, other: *Ints, c: bool) !void {
    const p = if (c) &list.items[0] else &other.items[0];
    try list.append(gpa, 1);
    p.* = 1;
}

fn unknownAlternative(gpa: Allocator, list: *Ints, other: *u32, c: bool) !void {
    const p = if (c) &list.items[0] else other;
    try list.append(gpa, 1);
    p.* = 1;
}

fn sameContainerInAllAlternatives(gpa: Allocator, map: *Map) !void {
    const p = map.getPtr(1) orelse map.getPtr(0) orelse return;
    try map.put(gpa, 1, 1);
    p.* = 1;
}

fn alternativeThatLeaves(gpa: Allocator, map: *Map) !void {
    const p = map.getPtr(1) orelse @panic("no element");
    try map.put(gpa, 1, 1);
    p.* = 1;
}

fn ownSliceAsAlternative(gpa: Allocator, list: *Ints, other: []const u32, c: bool) !void {
    try list.appendSlice(gpa, if (c) list.items else other);
}

fn setLength(gpa: Allocator, list: *Ints) !void {
    const p = &list.items[0];
    list.items.len = 1;
    try list.append(gpa, 1);
    p.* = 1;
}

// The rule does not know which code runs after a failure.
fn storedOutcome(gpa: Allocator, list: *Ints) !void {
    const p = &list.items[0];
    const outcome = list.append(gpa, 1);
    if (outcome) |_| {} else |_| p.* = 1;
}

test "a call that has to fail" {
    var list: Ints = .empty;
    defer list.deinit(std.testing.allocator);
    try list.append(std.testing.allocator, 1);
    const p = &list.items[0];
    try std.testing.expectError(error.OutOfMemory, list.appendNTimes(std.testing.failing_allocator, 1, 100));
    p.* = 1;
}

fn returnedOutcome(gpa: Allocator, list: *Ints) !void {
    const p = &list.items[0];
    defer p.* = 0;
    return list.append(gpa, 1);
}

fn outcomeAsValue(gpa: Allocator, list: *Ints) !void {
    const p = &list.items[0];
    const has_grown = if (list.append(gpa, 1)) |_| true else |_| false;
    if (!has_grown) p.* = 1;
}

// EXPECT: line=38 rule=invalidated-pointer severity=warning confidence=definite message=can have moved
// EXPECT: line=45 rule=invalidated-pointer severity=warning confidence=definite message=can have moved
// EXPECT: line=59 rule=invalidated-pointer severity=warning confidence=possible message=can have moved
// EXPECT: line=66 rule=invalidated-pointer severity=warning confidence=possible message=can have moved
// EXPECT: line=72 rule=invalidated-pointer severity=warning confidence=possible message=can have moved
// EXPECT: line=78 rule=invalidated-pointer severity=warning confidence=possible message=can have moved
// EXPECT: line=84 rule=invalidated-pointer severity=warning confidence=definite message=can have moved
// EXPECT: line=90 rule=invalidated-pointer severity=warning confidence=definite message=can have moved
// EXPECT: line=94 rule=invalidated-pointer severity=warning confidence=possible message=copies from its own
// EXPECT: line=101 rule=invalidated-pointer severity=warning confidence=definite message=can have moved
// EXPECT: line=122 rule=invalidated-pointer severity=warning confidence=possible message=can have moved
