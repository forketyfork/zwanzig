// EXPECT: none
// The error of `spawn` is handled with `catch`, or the handles are kept in a local array or list.
const std = @import("std");

fn work(n: *u32) void {
    n.* += 1;
}

fn returned() void {
    var n: u32 = 0;
    const t = std.Thread.spawn(.{}, work, .{&n}) catch return;
    defer t.join();
}

fn logged() void {
    var n: u32 = 0;
    const t = std.Thread.spawn(.{}, work, .{&n}) catch |err| {
        std.log.err("no thread: {}", .{err});
        return;
    };
    t.join();
}

fn assigned() void {
    var n: u32 = 0;
    var t: std.Thread = undefined;
    t = std.Thread.spawn(.{}, work, .{&n}) catch return;
    t.join();
}

fn array() void {
    var n: u32 = 0;
    var threads: [4]std.Thread = undefined;
    for (&threads) |*t| t.* = std.Thread.spawn(.{}, work, .{&n}) catch @panic("no thread");
    for (threads) |t| t.join();
}

fn arrayByIndex() void {
    var n: u32 = 0;
    var threads: [4]std.Thread = undefined;
    for (0..threads.len) |i| {
        threads[i] = std.Thread.spawn(.{}, work, .{&n}) catch @panic("no thread");
    }
    var i: usize = 0;
    while (i < threads.len) : (i += 1) {
        threads[i].join();
    }
}

fn deferredLoop() !void {
    var n: u32 = 0;
    var threads: [4]std.Thread = undefined;
    var started: usize = 0;
    defer for (threads[0..started]) |t| t.join();
    for (&threads, 0..) |*t, i| {
        t.* = try std.Thread.spawn(.{}, work, .{&n});
        started = i + 1;
    }
}

fn joinedOnError() !void {
    var n: u32 = 0;
    var threads: [4]std.Thread = undefined;
    var started: usize = 0;
    errdefer for (threads[0..started]) |t| t.join();
    for (&threads) |*t| {
        t.* = try std.Thread.spawn(.{}, work, .{&n});
        started += 1;
    }
    for (threads) |t| t.join();
}

fn allocatedHandles(gpa: std.mem.Allocator) !void {
    var n: u32 = 0;
    const threads = try gpa.alloc(std.Thread, 4);
    defer gpa.free(threads);
    for (threads) |*t| t.* = std.Thread.spawn(.{}, work, .{&n}) catch @panic("no thread");
    for (threads) |*t| {
        t.join();
    }
}

fn refilledAfterJoin() void {
    var n: u32 = 0;
    var threads: [4]std.Thread = undefined;
    for (0..2) |_| {
        for (&threads) |*t| t.* = std.Thread.spawn(.{}, work, .{&n}) catch @panic("no thread");
        for (threads) |t| t.join();
    }
}

fn firstAndOthers() void {
    var n: u32 = 0;
    var threads: [4]std.Thread = undefined;
    threads[0] = std.Thread.spawn(.{}, work, .{&n}) catch @panic("no thread");
    for (threads[1..]) |*t| t.* = std.Thread.spawn(.{}, work, .{&n}) catch @panic("no thread");
    for (threads) |t| t.join();
}

fn joinedInEachRound(count: usize) void {
    var n: u32 = 0;
    for (0..count) |_| {
        const t = std.Thread.spawn(.{}, work, .{&n}) catch return;
        t.join();
    }
}
