const std = @import("std");
const Allocator = std.mem.Allocator;
const Ints = std.ArrayList(u32);

fn onlyOnePath(gpa: Allocator, list: *Ints, c: bool) !void {
    const p = &list.items[0];
    if (c) try list.append(gpa, 1);
    p.* = 1;
}

fn otherPath(gpa: Allocator, list: *Ints, c: bool) !void {
    const p = &list.items[0];
    if (c) {
        try list.append(gpa, 1);
        return;
    }
    p.* = 1;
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
    defer p.* = 0;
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

// EXPECT: line=8 rule=invalidated-pointer severity=warning confidence=possible message=can have moved
// EXPECT: line=31 rule=invalidated-pointer severity=warning confidence=definite message=can have moved
