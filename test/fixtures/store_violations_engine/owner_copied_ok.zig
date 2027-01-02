// zwanzig-disable: unused-decl
const std = @import("std");
const Allocator = std.mem.Allocator;

// A copy of a struct owns what the struct owned, also when the struct itself ends.

const Item = struct { name: []u8, score: u32 };
const Outer = struct { item: Item };

extern fn cond() bool;
extern fn score() u32;

pub fn best(allocator: Allocator, n: usize) !void {
    var winner: Item = .{ .name = &.{}, .score = 0 };
    for (0..n) |_| {
        const name = try allocator.alloc(u8, 8);
        const item: Item = .{ .name = name, .score = score() };
        allocator.free(winner.name);
        winner = item;
    }
    allocator.free(winner.name);
}

pub fn optional(allocator: Allocator) !void {
    var kept: ?Item = null;
    if (cond()) {
        const name = try allocator.alloc(u8, 8);
        const item: Item = .{ .name = name, .score = 1 };
        kept = item;
    }
    if (kept) |item| allocator.free(item.name);
}

pub fn nested(allocator: Allocator) !Outer {
    const name = try allocator.alloc(u8, 8);
    const item: Item = .{ .name = name, .score = 1 };
    const outer: Outer = .{ .item = item };
    return outer;
}

pub fn nestedInOuterVariable(allocator: Allocator) !void {
    var outer: Outer = undefined;
    {
        const name = try allocator.alloc(u8, 8);
        const item: Item = .{ .name = name, .score = 1 };
        outer = .{ .item = item };
    }
    allocator.free(outer.item.name);
}

// EXPECT: none
