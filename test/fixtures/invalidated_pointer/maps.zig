const std = @import("std");
const Allocator = std.mem.Allocator;
const Map = std.AutoHashMapUnmanaged(u32, u32);

fn mapPut(gpa: Allocator, map: *Map) !u32 {
    const p = map.getPtr(1) orelse return 0;
    try map.put(gpa, 2, 2);
    return p.*;
}

fn mapGop(gpa: Allocator, map: *Map) !void {
    const gop = try map.getOrPut(gpa, 1);
    if (gop.found_existing) return;
    try map.put(gpa, 2, 2);
    gop.value_ptr.* = 1;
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
    while (it.next()) |entry| {
        try map.put(gpa, entry.key_ptr.* + 1, 0);
    }
}

fn mapPayload(gpa: Allocator, map: *Map) !void {
    if (map.getPtr(1)) |p| {
        try map.put(gpa, 2, 2);
        p.* = 1;
    }
}

fn arrayMapValues(gpa: Allocator, map: *std.AutoArrayHashMapUnmanaged(u32, u32)) !u32 {
    const values = map.values();
    try map.put(gpa, 2, 2);
    return values[0];
}

fn segmented(gpa: Allocator, list: *std.SegmentedList(u32, 4)) !void {
    const p = try list.addOne(gpa);
    try list.append(gpa, 1);
    p.* = 1;
}

// EXPECT: line=8 rule=invalidated-pointer severity=warning confidence=definite message=can have moved
// EXPECT: line=15 rule=invalidated-pointer severity=warning confidence=definite message=can have moved
// EXPECT: line=33 rule=invalidated-pointer severity=warning confidence=possible message=can have moved
// EXPECT: line=41 rule=invalidated-pointer severity=warning confidence=definite message=can have moved
// EXPECT: line=48 rule=invalidated-pointer severity=warning confidence=definite message=can have moved
