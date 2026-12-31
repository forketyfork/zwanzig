const std = @import("std");
// zwanzig-disable: unused-decl

// The release happens where the block is left, once, and an `errdefer` runs only with an error.

fn cond() bool {
    return true;
}

fn work(_: []u8) !void {}

fn twoScopes(allocator: std.mem.Allocator) !void {
    var buf: []u8 = undefined;
    {
        buf = try allocator.alloc(u8, 1);
        defer allocator.free(buf);
        try work(buf);
    }
    {
        buf = try allocator.alloc(u8, 2);
        defer allocator.free(buf);
        try work(buf);
    }
}

fn errdeferInLoop(allocator: std.mem.Allocator) !void {
    while (cond()) {
        const buf = try allocator.alloc(u8, 1);
        errdefer allocator.free(buf);
        if (cond()) {
            allocator.free(buf);
            continue;
        }
        try work(buf);
        allocator.free(buf);
    }
}

fn leakPastErrdefer(allocator: std.mem.Allocator) !void {
    const buf = try allocator.alloc(u8, 1);
    errdefer allocator.free(buf);
    if (cond()) return;
    allocator.free(buf);
}

fn usedAfterBlock(allocator: std.mem.Allocator) !void {
    const buf = try allocator.alloc(u8, 1);
    {
        defer allocator.free(buf);
        try work(buf);
    }
    std.mem.doNotOptimizeAway(buf);
}

fn freedBeforeDefer(allocator: std.mem.Allocator) !void {
    const buf = try allocator.alloc(u8, 1);
    defer allocator.free(buf);
    allocator.free(buf);
}

fn returnsUnwrapped(allocator: std.mem.Allocator, source: anytype) !u8 {
    const buf = try allocator.alloc(u8, 1);
    errdefer allocator.free(buf);
    const n = try source.count();
    allocator.free(buf);
    return n;
}

fn returnsDefault(allocator: std.mem.Allocator, source: anytype) !u8 {
    const buf = try allocator.alloc(u8, 1);
    errdefer allocator.free(buf);
    const n = source.count() catch 0;
    allocator.free(buf);
    return n;
}

// CONFIG: {"use_widening": false}
// EXPECT: line=40 rule=store-violations-engine severity=error message=resource leak
// EXPECT: line=52 rule=store-violations-engine severity=error message=use after free
// EXPECT: line=57 rule=store-violations-engine severity=error message=double-free
