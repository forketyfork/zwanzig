const std = @import("std");

extern fn cond() bool;

fn run(x: *u32) void {
    x.* = 1;
}

// The jump leaves the thread running with a pointer to the frame.

fn breakBeforeJoin() !void {
    var x: u32 = 0;
    while (true) {
        const t = try std.Thread.spawn(.{}, run, .{&x});
        if (cond()) break;
        t.join();
    }
}

fn continueBeforeJoin() !void {
    var x: u32 = 0;
    while (cond()) {
        const t = try std.Thread.spawn(.{}, run, .{&x});
        if (cond()) continue;
        t.join();
    }
}

fn breakAfterJoin() !void {
    var x: u32 = 0;
    while (true) {
        const t = try std.Thread.spawn(.{}, run, .{&x});
        t.join();
        if (cond()) break;
    }
}

// EXPECT: line=14 rule=stack-escape-engine severity=error message=via thread
// EXPECT: line=23 rule=stack-escape-engine severity=error message=via thread
