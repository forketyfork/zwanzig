// A path without a join after the spawn, or a loop that may leave out a thread.
const std = @import("std");

fn work(n: *u32) void {
    n.* += 1;
}

fn otherReturn(early: bool) void {
    var n: u32 = 0;
    const t = std.Thread.spawn(.{}, work, .{&n}) catch return;
    if (early) return;
    t.join();
}

fn handlerSpawns() void {
    var n: u32 = 0;
    const t = std.Thread.spawn(.{}, work, .{&n}) catch std.Thread.spawn(.{}, work, .{&n}) catch return;
    t.detach();
}

fn arrayWithoutJoin() !void {
    var n: u32 = 0;
    var threads: [4]std.Thread = undefined;
    for (&threads) |*t| t.* = try std.Thread.spawn(.{}, work, .{&n});
}

fn arrayDetached() !void {
    var n: u32 = 0;
    var threads: [4]std.Thread = undefined;
    for (&threads) |*t| t.* = try std.Thread.spawn(.{}, work, .{&n});
    for (threads) |t| t.detach();
}

fn oneOfArray() !void {
    var n: u32 = 0;
    var threads: [4]std.Thread = undefined;
    for (&threads) |*t| t.* = try std.Thread.spawn(.{}, work, .{&n});
    threads[0].join();
}

fn loopThatEndsEarly(count: usize) !void {
    var n: u32 = 0;
    var threads: [4]std.Thread = undefined;
    for (&threads) |*t| t.* = try std.Thread.spawn(.{}, work, .{&n});
    for (threads, 0..) |t, i| {
        if (i == count) break;
        t.join();
    }
}

fn otherArray() !void {
    var n: u32 = 0;
    var threads: [4]std.Thread = undefined;
    var others: [4]std.Thread = undefined;
    for (&threads) |*t| t.* = try std.Thread.spawn(.{}, work, .{&n});
    for (&others) |*t| t.* = try std.Thread.spawn(.{}, work, .{&global});
    for (others) |t| t.join();
}

var global: u32 = 0;

fn laterRoundFails() !void {
    var n: u32 = 0;
    var threads: [4]std.Thread = undefined;
    for (&threads) |*t| t.* = try std.Thread.spawn(.{}, work, .{&n});
    for (threads) |t| t.join();
}

fn laterSpawnFails() void {
    var n: u32 = 0;
    var threads: [4]std.Thread = undefined;
    for (&threads) |*t| t.* = std.Thread.spawn(.{}, work, .{&n}) catch return;
    for (threads) |t| t.join();
}

fn roundWithoutJoin(skip: bool) void {
    var n: u32 = 0;
    while (true) {
        const t = std.Thread.spawn(.{}, work, .{&n}) catch return;
        if (!skip) t.join();
    }
}

fn overwrittenHandle() void {
    var n: u32 = 0;
    var t: std.Thread = undefined;
    for (0..3) |_| t = std.Thread.spawn(.{}, work, .{&n}) catch @panic("no thread");
    t.join();
}

fn oneDetached() void {
    var n: u32 = 0;
    var threads: [4]std.Thread = undefined;
    for (&threads) |*t| t.* = std.Thread.spawn(.{}, work, .{&n}) catch @panic("no thread");
    threads[0].detach();
    for (threads[1..]) |t| t.join();
}

const Pools = struct { a: [2]std.Thread, b: [2]std.Thread };

fn otherField() void {
    var n: u32 = 0;
    var pools: Pools = undefined;
    for (&pools.a) |*t| t.* = std.Thread.spawn(.{}, work, .{&n}) catch @panic("no thread");
    for (pools.b) |t| t.join();
}

fn filledTwice() void {
    var n: u32 = 0;
    var threads: [4]std.Thread = undefined;
    for (&threads) |*t| t.* = std.Thread.spawn(.{}, work, .{&n}) catch @panic("no thread");
    for (&threads) |*t| t.* = std.Thread.spawn(.{}, work, .{&global}) catch @panic("no thread");
    for (threads) |t| t.join();
}

fn refilledInOuterLoop() void {
    var n: u32 = 0;
    var threads: [4]std.Thread = undefined;
    defer for (threads) |t| t.join();
    for (0..2) |_| {
        for (&threads) |*t| t.* = std.Thread.spawn(.{}, work, .{&n}) catch @panic("no thread");
    }
}

fn fixedElementInLoop() void {
    var n: u32 = 0;
    var threads: [4]std.Thread = undefined;
    for (&threads) |*t| t.* = std.Thread.spawn(.{}, work, .{&n}) catch @panic("no thread");
    for (0..1) |_| threads[0].join();
}

fn wrappedIndex() void {
    var n: u32 = 0;
    var threads: [4]std.Thread = undefined;
    for (0..100) |i| {
        threads[i % 4] = std.Thread.spawn(.{}, work, .{&n}) catch @panic("no thread");
    }
    for (threads) |t| t.join();
}

fn sameElementInEachRound() void {
    var n: u32 = 0;
    var threads: [4]std.Thread = undefined;
    for (0..100) |_| {
        threads[0] = std.Thread.spawn(.{}, work, .{&n}) catch @panic("no thread");
    }
    for (threads) |t| t.join();
}

fn sameElementTwice() void {
    var n: u32 = 0;
    var threads: [4]std.Thread = undefined;
    threads[0] = std.Thread.spawn(.{}, work, .{&n}) catch @panic("no thread");
    threads[0] = std.Thread.spawn(.{}, work, .{&n}) catch @panic("no thread");
    for (threads) |t| t.join();
}

fn unknownElementAfterAll(slot: usize) void {
    var n: u32 = 0;
    var threads: [4]std.Thread = undefined;
    for (&threads) |*t| t.* = std.Thread.spawn(.{}, work, .{&n}) catch @panic("no thread");
    threads[slot] = std.Thread.spawn(.{}, work, .{&n}) catch @panic("no thread");
    for (threads) |t| t.join();
}

fn filledTwiceBySlices() void {
    var n: u32 = 0;
    var threads: [4]std.Thread = undefined;
    for (&threads) |*t| t.* = std.Thread.spawn(.{}, work, .{&n}) catch @panic("no thread");
    for (threads[0..]) |*t| t.* = std.Thread.spawn(.{}, work, .{&n}) catch @panic("no thread");
    for (threads) |t| t.join();
}

fn counterStartsAgain() void {
    var n: u32 = 0;
    var threads: [8]std.Thread = undefined;
    var i: usize = 0;
    while (i < 8) : (i += 1) threads[i] = std.Thread.spawn(.{}, work, .{&n}) catch @panic("no thread");
    i = 0;
    while (i < 8) : (i += 1) threads[i] = std.Thread.spawn(.{}, work, .{&n}) catch @panic("no thread");
    for (threads) |t| t.join();
}

fn counterWithoutStep() void {
    var n: u32 = 0;
    var threads: [8]std.Thread = undefined;
    var count: usize = 0;
    threads[count] = std.Thread.spawn(.{}, work, .{&n}) catch @panic("no thread");
    threads[count] = std.Thread.spawn(.{}, work, .{&n}) catch @panic("no thread");
    count += 1;
    for (threads) |t| t.join();
}

fn counterWrapsAround() void {
    var n: u32 = 0;
    var threads: [8]std.Thread = undefined;
    var count: usize = 0;
    for (0..100) |_| {
        threads[count] = std.Thread.spawn(.{}, work, .{&n}) catch @panic("no thread");
        count += 1;
        if (count == 8) count = 0;
    }
    for (threads) |t| t.join();
}

// EXPECT: line=10 rule=stack-escape-engine severity=error
// EXPECT: line=17 rule=stack-escape-engine severity=error
// EXPECT: line=17 rule=stack-escape-engine severity=error
// EXPECT: line=24 rule=stack-escape-engine severity=error
// EXPECT: line=30 rule=stack-escape-engine severity=error
// EXPECT: line=37 rule=stack-escape-engine severity=error
// EXPECT: line=44 rule=stack-escape-engine severity=error
// EXPECT: line=55 rule=stack-escape-engine severity=error
// EXPECT: line=65 rule=stack-escape-engine severity=error
// EXPECT: line=72 rule=stack-escape-engine severity=error
// EXPECT: line=79 rule=stack-escape-engine severity=error
// EXPECT: line=87 rule=stack-escape-engine severity=error
// EXPECT: line=94 rule=stack-escape-engine severity=error
// EXPECT: line=104 rule=stack-escape-engine severity=error
// EXPECT: line=111 rule=stack-escape-engine severity=error
// EXPECT: line=121 rule=stack-escape-engine severity=error
// EXPECT: line=128 rule=stack-escape-engine severity=error
// EXPECT: line=136 rule=stack-escape-engine severity=error
// EXPECT: line=145 rule=stack-escape-engine severity=error
// EXPECT: line=153 rule=stack-escape-engine severity=error
// EXPECT: line=161 rule=stack-escape-engine severity=error
// EXPECT: line=169 rule=stack-escape-engine severity=error
// EXPECT: line=178 rule=stack-escape-engine severity=error
// EXPECT: line=188 rule=stack-escape-engine severity=error
// EXPECT: line=199 rule=stack-escape-engine severity=error
