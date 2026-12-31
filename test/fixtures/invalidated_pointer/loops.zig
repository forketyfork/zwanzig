const std = @import("std");
const Allocator = std.mem.Allocator;
const Ints = std.ArrayList(u32);

fn secondRound(gpa: Allocator, list: *Ints, n: usize) !void {
    const p = &list.items[0];
    for (0..n) |_| {
        p.* += 1;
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

fn loopOver(gpa: Allocator, list: *Ints) !void {
    for (list.items) |x| {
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
        x.* = 1;
        break;
    }
}

// EXPECT: line=8 rule=invalidated-pointer severity=warning confidence=possible message=can have moved
// EXPECT: line=22 col=10 end_col=20 rule=invalidated-pointer severity=warning confidence=definite message=the loop goes on
// EXPECT: line=46 rule=invalidated-pointer severity=warning confidence=definite message=can have moved
