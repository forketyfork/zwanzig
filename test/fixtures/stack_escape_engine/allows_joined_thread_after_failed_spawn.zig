const std = @import("std");

extern fn cond() bool;

fn run(x: *u32) void {
    x.* = 1;
}

// No thread runs where the handler of a failed `spawn` leaves.

fn catchReturn() void {
    var x: u32 = 0;
    const t = std.Thread.spawn(.{}, run, .{&x}) catch return;
    t.join();
}

fn catchBreak() void {
    var x: u32 = 0;
    while (true) {
        const t = std.Thread.spawn(.{}, run, .{&x}) catch break;
        t.join();
    }
}

fn catchContinue() void {
    var x: u32 = 0;
    var t: std.Thread = undefined;
    while (cond()) {
        t = std.Thread.spawn(.{}, run, .{&x}) catch |err| {
            std.log.err("{}", .{err});
            continue;
        };
        t.join();
    }
}

// The check does not follow a handle that is a part of a larger value.

fn inBlock() !void {
    var x: u32 = 0;
    const t = blk: {
        break :blk try std.Thread.spawn(.{}, run, .{&x});
    };
    t.join();
}

fn inBranch(use: bool) !void {
    var x: u32 = 0;
    const t: ?std.Thread = if (use) try std.Thread.spawn(.{}, run, .{&x}) else null;
    defer if (t) |handle| handle.join();
}

fn inArray() !void {
    var x: u32 = 0;
    const threads = [_]std.Thread{try std.Thread.spawn(.{}, run, .{&x})};
    for (threads) |t| t.join();
}

// EXPECT: none
