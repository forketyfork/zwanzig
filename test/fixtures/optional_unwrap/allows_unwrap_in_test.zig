// EXPECT: none
const std = @import("std");

test "declaration" {
    const p = next();
    const v = p.?;
    try std.testing.expectEqual(1, v);
}

test "set through a pointer" {
    var p: ?u8 = null;
    fill(&p);
    const v = p.?;
    try std.testing.expectEqual(1, v);
}

test "callback" {
    const S = struct {
        fn call(ud: ?*anyopaque) void {
            const p: *u8 = @ptrCast(ud.?);
            p.* = 1;
        }
    };
    var n: u8 = 0;
    S.call(&n);
}

fn fill(p: *?u8) void {
    p.* = 1;
}

fn next() ?u8 {
    return 1;
}
