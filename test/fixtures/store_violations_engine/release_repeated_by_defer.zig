// zwanzig-disable: unused-decl
const std = @import("std");

// One path releases the resource, and the paths meet before the deferred release.

fn cond() bool {
    return true;
}

fn work(_: []const u8) !void {}

pub fn inBranch(allocator: std.mem.Allocator, done: bool) !void {
    const buf = try allocator.alloc(u8, 4);
    defer allocator.free(buf);
    if (done) allocator.free(buf);
}

pub fn beforeReturn(allocator: std.mem.Allocator, a: bool, b: bool) !void {
    const buf = try allocator.alloc(u8, 4);
    defer allocator.free(buf);
    if (b) {
        allocator.free(buf);
        return error.Early;
    }
    if (a) return error.Late;
}

pub fn beforeBreak(allocator: std.mem.Allocator, n: usize) !void {
    const buf = try allocator.alloc(u8, 4);
    defer allocator.free(buf);
    for (0..n) |i| {
        if (i == 3) {
            allocator.free(buf);
            break;
        }
    }
}

pub fn closed(io: std.Io, dir: std.Io.Dir, done: bool) !void {
    const file = try dir.openFile(io, "a", .{});
    defer file.close(io);
    if (done) file.close(io);
}

pub fn onError(allocator: std.mem.Allocator, done: bool) !void {
    const buf = try allocator.alloc(u8, 4);
    errdefer allocator.free(buf);
    if (done) allocator.free(buf);
    try work("a");
}

pub fn gotOtherMemory(allocator: std.mem.Allocator) !void {
    var buf = try allocator.alloc(u8, 4);
    defer allocator.free(buf);
    while (cond()) {
        const next = try allocator.alloc(u8, buf.len * 2);
        allocator.free(buf);
        buf = next;
        try work(buf);
    }
}

pub fn conditionInDefer(allocator: std.mem.Allocator, done: bool) !void {
    const buf = try allocator.alloc(u8, 4);
    defer if (!done) allocator.free(buf);
    if (done) allocator.free(buf);
}

pub fn blockLeftInDefer(allocator: std.mem.Allocator, done: bool) !void {
    const buf = try allocator.alloc(u8, 4);
    defer blk: {
        if (done) break :blk;
        allocator.free(buf);
    }
    if (done) allocator.free(buf);
}

pub fn emptyNeedsNoRelease(allocator: std.mem.Allocator, n: usize) !void {
    const buf: []u8 = allocator.alloc(u8, n) catch &.{};
    defer if (buf.len > 0) allocator.free(buf);
    try work(buf);
}

pub fn fileOfDirectory(io: std.Io, parent: std.Io.Dir) !void {
    var opened = parent.openDir(io, "a", .{ .iterate = true }) catch null;
    if (opened) |*dir| {
        defer dir.close(io);
        var entries = dir.iterate();
        while (try entries.next(io)) |entry| {
            const file = try dir.openFile(io, entry.name, .{});
            defer file.close(io);
        }
    }
}

// EXPECT: line=14 rule=store-violations-engine severity=error message=double-free
// EXPECT: line=20 rule=store-violations-engine severity=error message=double-free
// EXPECT: line=30 rule=store-violations-engine severity=error message=double-free
// EXPECT: line=41 rule=store-violations-engine severity=error message=double-close
// Without an error and with `done` false, nothing releases the resource.
// EXPECT: line=46 rule=store-violations-engine severity=error message=resource leak
// EXPECT: line=47 rule=store-violations-engine severity=error message=double-free
