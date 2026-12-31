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

fn joinedBeforeRestart() void {
    var n: u32 = 0;
    var t: std.Thread = undefined;
    for (0..3) |i| {
        if (i > 0) t.join();
        t = std.Thread.spawn(.{}, work, .{&n}) catch @panic("no thread");
    }
    t.join();
}

fn startedInOneRound() void {
    var n: u32 = 0;
    var t: std.Thread = undefined;
    for (0..3) |i| {
        if (i == 0) t = std.Thread.spawn(.{}, work, .{&n}) catch @panic("no thread");
    }
    t.join();
}

fn slidingWindow() void {
    var n: u32 = 0;
    var threads: [4]std.Thread = undefined;
    for (0..100) |i| {
        if (i >= 4) threads[i % 4].join();
        threads[i % 4] = std.Thread.spawn(.{}, work, .{&n}) catch @panic("no thread");
    }
    for (threads) |t| t.join();
}

fn countedByHand() void {
    var n: u32 = 0;
    var threads: [4]std.Thread = undefined;
    var started: usize = 0;
    for (0..2) |_| {
        threads[started] = std.Thread.spawn(.{}, work, .{&n}) catch @panic("no thread");
        started += 1;
    }
    while (started < 4) {
        threads[started] = std.Thread.spawn(.{}, work, .{&n}) catch @panic("no thread");
        started += 1;
    }
    while (started > 0) {
        started -= 1;
        threads[started].join();
    }
}

fn halves() void {
    var n: u32 = 0;
    var threads: [4]std.Thread = undefined;
    for (0..2) |i| threads[i] = std.Thread.spawn(.{}, work, .{&n}) catch @panic("no thread");
    for (2..4) |i| threads[i] = std.Thread.spawn(.{}, work, .{&n}) catch @panic("no thread");
    for (threads) |t| t.join();
}

fn partsWithRuntimeBound(middle: usize) void {
    var n: u32 = 0;
    var threads: [4]std.Thread = undefined;
    for (threads[0..middle]) |*t| t.* = std.Thread.spawn(.{}, work, .{&n}) catch @panic("no thread");
    for (threads[middle..]) |*t| t.* = std.Thread.spawn(.{}, work, .{&n}) catch @panic("no thread");
    for (threads) |t| t.join();
}

fn twoArraysInOneLoop() void {
    var n: u32 = 0;
    var a: [2]std.Thread = undefined;
    var b: [2]std.Thread = undefined;
    for (&a) |*t| t.* = std.Thread.spawn(.{}, work, .{&n}) catch @panic("no thread");
    for (&b) |*t| t.* = std.Thread.spawn(.{}, work, .{&n}) catch @panic("no thread");
    for (a, b) |x, y| {
        x.join();
        y.join();
    }
}

fn mayFail() !void {}

fn joinedOnLaterError() !void {
    var n: u32 = 0;
    var threads: [4]std.Thread = undefined;
    for (&threads) |*t| t.* = std.Thread.spawn(.{}, work, .{&n}) catch @panic("no thread");
    errdefer for (threads) |t| t.join();
    try mayFail();
    mayFail() catch |err| return err;
    if (n == 7) return error.Failed;
    for (threads) |t| t.join();
}

fn guardedRestartThatFails() !void {
    var n: u32 = 0;
    var t: std.Thread = undefined;
    for (0..3) |i| {
        if (i > 0) t.join();
        t = try std.Thread.spawn(.{}, work, .{&n});
    }
    t.join();
}

fn startedOnce() void {
    var n: u32 = 0;
    var t: std.Thread = undefined;
    var started = false;
    while (!started) {
        t = std.Thread.spawn(.{}, work, .{&n}) catch continue;
        started = true;
    }
    t.join();
}

fn startedInRoundAfterJump() void {
    var n: u32 = 0;
    var t: std.Thread = undefined;
    for (0..3) |i| {
        if (i != 1) continue;
        t = std.Thread.spawn(.{}, work, .{&n}) catch @panic("no thread");
    }
    t.join();
}

fn retriedRestart() void {
    var n: u32 = 0;
    var t: std.Thread = undefined;
    for (0..3) |i| {
        if (i > 0) t.join();
        while (true) {
            t = std.Thread.spawn(.{}, work, .{&n}) catch continue;
            break;
        }
    }
    t.join();
}

fn counterStartsAgainForJoin() void {
    var n: u32 = 0;
    var threads: [8]std.Thread = undefined;
    var i: usize = 0;
    while (i < threads.len) : (i += 1) threads[i] = std.Thread.spawn(.{}, work, .{&n}) catch @panic("no thread");
    i = 0;
    while (i < threads.len) : (i += 1) threads[i].join();
}
