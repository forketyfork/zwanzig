// EXPECT: none
const std = @import("std");

fn work(n: *u32) void {
    n.* += 1;
}

fn f(out: []u32) !void {
    var n: u32 = 0;
    const t = try std.Thread.spawn(.{}, work, .{&n});
    defer {
        out[0] = 0;
        out[0] = 0;
        out[0] = 0;
        out[0] = 0;
        out[0] = 0;
        out[0] = 0;
        out[0] = 0;
        out[0] = 0;
        out[0] = 0;
        out[0] = 0;
        out[0] = 0;
        out[0] = 0;
        out[0] = 0;
        out[0] = 0;
        out[0] = 0;
        out[0] = 0;
        out[0] = 0;
        out[0] = 0;
        out[0] = 0;
        out[0] = 0;
        out[0] = 0;
        out[0] = 0;
        out[0] = 0;
        out[0] = 0;
        out[0] = 0;
        out[0] = 0;
        out[0] = 0;
        out[0] = 0;
        out[0] = 0;
        out[0] = 0;
        out[0] = 0;
        out[0] = 0;
        out[0] = 0;
        out[0] = 0;
        out[0] = 0;
        out[0] = 0;
        out[0] = 0;
        out[0] = 0;
        out[0] = 0;
        out[0] = 0;
        out[0] = 0;
        out[0] = 0;
        out[0] = 0;
        out[0] = 0;
        out[0] = 0;
        out[0] = 0;
        out[0] = 0;
        out[0] = 0;
        out[0] = 0;
        out[0] = 0;
        out[0] = 0;
        out[0] = 0;
        out[0] = 0;
        out[0] = 0;
        out[0] = 0;
        out[0] = 0;
        out[0] = 0;
        out[0] = 0;
        out[0] = 0;
        out[0] = 0;
        out[0] = 0;
        out[0] = 0;
        out[0] = 0;
        out[0] = 0;
        out[0] = 0;
        t.join();
    }
}
