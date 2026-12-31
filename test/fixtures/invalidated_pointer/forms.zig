const std = @import("std");
const Allocator = std.mem.Allocator;
const Node = struct { value: u32, grid: [4]u32, next: ?*Node, name: []u8 };
const List = std.ArrayList(Node);
const Ints = std.ArrayList(u32);
const Map = std.AutoHashMapUnmanaged(u32, u32);
const Pair = struct { a: Ints, b: Ints };

fn append(gpa: Allocator, list: *Ints) !u32 {
    const p = &list.items[0];
    try list.append(gpa, 2);
    return p.*; // BAD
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
    return tail[0] + @as(u32, @intCast(n)); // BAD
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
    cell.* = 1; // BAD
    row[0] = 2; // BAD
}
fn throughPointer(gpa: Allocator, list: *std.ArrayList(*Node)) !void {
    const value = &list.items[0].value;
    try list.append(gpa, undefined);
    value.* = 1;
}
fn failedGrowth(gpa: Allocator, list: *Ints) !void {
    const p = &list.items[0];
    errdefer p.* = 0;
    list.append(gpa, 1) catch {
        p.* = 5;
        return error.Full;
    };
}
fn deferred(gpa: Allocator, list: *Ints) !void {
    const p = &list.items[0];
    defer p.* = 0; // BAD
    try list.append(gpa, 1);
}
fn deferredInBlock(gpa: Allocator, list: *Ints) !void {
    {
        const p = &list.items[0];
        defer p.* = 0;
        p.* = 1;
    }
    try list.append(gpa, 1);
}
fn secondRound(gpa: Allocator, list: *Ints, n: usize) !void {
    const p = &list.items[0];
    for (0..n) |_| {
        p.* += 1; // BAD possible
        try list.append(gpa, 1);
    }
}
fn takenInLoop(gpa: Allocator, list: *Ints, n: usize) !void {
    for (0..n) |i| {
        const p = &list.items[i];
        p.* += 1;
        try list.append(gpa, 1);
    }
}
fn twoLists(gpa: Allocator, pair: *Pair) !void {
    const pa = &pair.a.items[0];
    const pb = &pair.b.items[0];
    try pair.a.append(gpa, 1);
    pb.* = 1;
    pa.* = 1; // BAD
}
fn onlyOnePath(gpa: Allocator, list: *Ints, c: bool) !void {
    const p = &list.items[0];
    if (c) try list.append(gpa, 1);
    p.* = 1; // BAD possible
}
fn otherPath(gpa: Allocator, list: *Ints, c: bool) !void {
    const p = &list.items[0];
    if (c) {
        try list.append(gpa, 1);
        return;
    }
    p.* = 1;
}
fn loopOver(gpa: Allocator, list: *Ints) !void {
    for (list.items) |x| { // BAD
        try list.append(gpa, x);
    }
}
fn loopOverThenBreak(gpa: Allocator, list: *Ints) !void {
    for (list.items) |x| {
        if (x == 1) {
            try list.append(gpa, x);
            break;
        }
    }
}
fn loopByPointer(gpa: Allocator, list: *Ints, other: *Ints) !void {
    for (list.items) |*x| {
        try other.append(gpa, x.*);
        x.* = 1;
    }
}
fn loopByPointerGrow(gpa: Allocator, list: *Ints) !void {
    for (list.items) |*x| {
        try list.append(gpa, 1);
        x.* = 1; // BAD
        break;
    }
}
fn mapPut(gpa: Allocator, map: *Map) !u32 {
    const p = map.getPtr(1) orelse return 0;
    try map.put(gpa, 2, 2);
    return p.*; // BAD
}
fn mapGop(gpa: Allocator, map: *Map) !void {
    const gop = try map.getOrPut(gpa, 1);
    if (gop.found_existing) return;
    try map.put(gpa, 2, 2);
    gop.value_ptr.* = 1; // BAD
}
fn mapGopSafe(gpa: Allocator, map: *Map) !bool {
    const gop = try map.getOrPut(gpa, 1);
    gop.value_ptr.* = 1;
    try map.put(gpa, 2, 2);
    return gop.found_existing;
}
fn mapRemove(map: *Map) u32 {
    const p = map.getPtr(1) orelse return 0;
    _ = map.remove(2);
    return p.*;
}
fn mapIterate(gpa: Allocator, map: *Map) !void {
    var it = map.iterator();
    while (it.next()) |entry| { // BAD possible
        try map.put(gpa, entry.key_ptr.* + 1, 0);
    }
}
fn mapPayload(gpa: Allocator, map: *Map) !void {
    if (map.getPtr(1)) |p| {
        try map.put(gpa, 2, 2);
        p.* = 1; // BAD
    }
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
    p.* = 1; // BAD
}
fn assumed(list: *Ints) void {
    const p = &list.items[0];
    list.appendAssumeCapacity(1);
    p.* = 1;
}
fn ownSlice(gpa: Allocator, list: *Ints) !void {
    try list.appendSlice(gpa, list.items[0..2]); // BAD
}
fn addOne(gpa: Allocator, list: *Ints) !void {
    const a = try list.addOne(gpa);
    const b = try list.addOne(gpa);
    b.* = 1;
    a.* = 1; // BAD
}
fn localAlias(gpa: Allocator, pair: *Pair) !void {
    const list = &pair.a;
    const p = &list.items[0];
    try pair.a.append(gpa, 1);
    p.* = 1; // BAD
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
    p.* = 1; // BAD
}
fn argumentsFirst(gpa: Allocator, list: *Ints) !void {
    const p = &list.items[0];
    try list.append(gpa, p.*);
}
fn sameStatement(gpa: Allocator, list: *Ints) !void {
    const p = &list.items[0];
    sum(try list.addOne(gpa), p.*); // BAD
}
fn returned(gpa: Allocator, list: *Ints) !*u32 {
    const p = &list.items[0];
    try list.append(gpa, 1);
    return p; // BAD
}
fn compared(gpa: Allocator, list: *Ints) !bool {
    const p = &list.items[0];
    try list.append(gpa, 1);
    return p == &list.items[0];
}
fn sum(a: *u32, b: u32) void {
    a.* = b;
}
fn fill(list: *Ints) void {
    _ = list;
}
fn look(list: Ints) void {
    _ = list;
}
test {
    _ = &append; _ = &again; _ = &slices; _ = &copies; _ = &insideElement; _ = &throughPointer; _ = &failedGrowth; _ = &deferred; _ = &deferredInBlock;
    _ = &secondRound; _ = &takenInLoop; _ = &twoLists; _ = &onlyOnePath; _ = &otherPath; _ = &loopOver; _ = &loopOverThenBreak; _ = &loopByPointer;
    _ = &loopByPointerGrow; _ = &mapPut; _ = &mapGop; _ = &mapGopSafe; _ = &mapRemove; _ = &mapIterate; _ = &mapPayload; _ = &reserved; _ = &reservedLate;
    _ = &assumed; _ = &ownSlice; _ = &addOne; _ = &localAlias; _ = &escapes; _ = &readOnly; _ = &argumentsFirst; _ = &sameStatement; _ = &returned; _ = &compared;
}
