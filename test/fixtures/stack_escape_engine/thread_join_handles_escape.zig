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

// EXPECT: line=10 rule=stack-escape-engine severity=error
// EXPECT: line=17 rule=stack-escape-engine severity=error
// EXPECT: line=24 rule=stack-escape-engine severity=error
// EXPECT: line=30 rule=stack-escape-engine severity=error
// EXPECT: line=37 rule=stack-escape-engine severity=error
// EXPECT: line=44 rule=stack-escape-engine severity=error
// EXPECT: line=55 rule=stack-escape-engine severity=error
