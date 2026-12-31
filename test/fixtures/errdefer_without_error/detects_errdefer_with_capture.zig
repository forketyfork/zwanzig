// SKIP_FRONTEND: zig_0_17
const std = @import("std");

fn log(n: *u32) void {
    errdefer |err| std.log.err("{}", .{err});
    n.* = 1;
}

// EXPECT: line=5 rule=errdefer-without-error severity=warning message=never runs
