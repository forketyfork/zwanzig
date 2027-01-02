// zwanzig-disable: unused-decl
const std = @import("std");
const Allocator = std.mem.Allocator;

// The iterations of a loop meet where it goes back to its start, and behind the loop. A path
// that leaks must not be taken for one that does not.

extern fn cond(n: usize) bool;
extern fn use(buf: []const u8) void;

pub fn onBreak(allocator: Allocator, n: usize) !void {
    while (n > 1) {
        const buf = try allocator.alloc(u8, 1);
        if (n > 2) break;
        allocator.free(buf);
    }
}

pub fn onContinue(allocator: Allocator, n: usize) !void {
    for (0..n) |i| {
        const buf = try allocator.alloc(u8, 1);
        if (cond(i)) continue;
        allocator.free(buf);
    }
}

pub fn atEndOfBody(allocator: Allocator, n: usize) !void {
    for (0..n) |i| {
        const buf = try allocator.alloc(u8, 1);
        if (!cond(i)) {
            allocator.free(buf);
            continue;
        }
    }
}

pub fn inInnerLoop(allocator: Allocator, n: usize) !void {
    for (0..n) |i| {
        for (0..i) |j| {
            const buf = try allocator.alloc(u8, 1);
            if (cond(j)) break;
            allocator.free(buf);
        }
    }
}

pub fn releasedOnEachPath(allocator: Allocator, n: usize) !void {
    for (0..n) |i| {
        const buf = try allocator.alloc(u8, 1);
        if (cond(i)) {
            allocator.free(buf);
            continue;
        }
        use(buf);
        allocator.free(buf);
    }
}

pub fn replaced(allocator: Allocator, n: usize) !void {
    var buf = try allocator.alloc(u8, 1);
    defer allocator.free(buf);
    for (0..n) |i| {
        if (cond(i)) continue;
        const next = try allocator.alloc(u8, buf.len * 2);
        allocator.free(buf);
        buf = next;
    }
}

pub fn setToNull(allocator: Allocator, n: usize, text: ?[]const u8) !void {
    var copy: ?[]u8 = null;
    for (0..n) |i| {
        if (cond(i)) {
            if (copy) |old| allocator.free(old);
            copy = null;
        }
        if (text) |value| {
            if (copy == null) copy = try allocator.dupe(u8, value);
        }
    }
    if (copy) |last| allocator.free(last);
}

// EXPECT: line=13 rule=store-violations-engine severity=error message=resource leak
// EXPECT: line=21 rule=store-violations-engine severity=error message=resource leak
// EXPECT: line=29 rule=store-violations-engine severity=error message=resource leak
// EXPECT: line=40 rule=store-violations-engine severity=error message=resource leak
