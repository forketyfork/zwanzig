// EXPECT: none
const std = @import("std");

// The null check after the unwrap, and the states of the inlined function, say nothing about it.
fn cleanup(n: *u32) void {
    n.* += 1;
    log("a");
    log("b");
    log("c");
}

test "value" {
    var p: ?u8 = 5;
    const v = p.?;
    try std.testing.expectEqual(5, v);
    p = next();
    var n: u32 = 0;
    if (p == null) {
        cleanup(&n);
    }
}

fn log(text: []const u8) void {
    std.log.debug("{s}", .{text});
}

fn next() ?u8 {
    return 1;
}
