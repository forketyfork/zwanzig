const std = @import("std");
const Node = struct { next: ?*Node };
const Handle = u32;
const Maybe = ?*Node;

fn optional(allocator: std.mem.Allocator) ?[]u8 {
    const buf = allocator.alloc(u8, 4) catch return null;
    errdefer allocator.free(buf);
    if (buf[0] == 0) return null;
    return buf;
}

fn nothing(n: *u32) void {
    errdefer n.* = 0;
    n.* += 1;
}

fn alias(n: *u32) Handle {
    errdefer n.* = 0;
    return n.*;
}

fn aliasOfOptional(n: *u32) Maybe {
    errdefer n.* = 0;
    return null;
}

fn container(n: *u32) Node {
    errdefer n.* = 0;
    n.* = 1;
    return .{ .next = null };
}

fn nestedBlock(n: *u32) bool {
    if (n.* == 0) {
        errdefer n.* = 0;
        n.* = 2;
    }
    return true;
}

fn outer() !void {
    const Inner = struct {
        fn run(n: *u32) void {
            errdefer n.* = 0;
        }
    };
    var n: u32 = 0;
    Inner.run(&n);
}

// The error of a block is a value and does not run the errdefer.
fn blockValue(n: *u32) u8 {
    const r: error{A}!u8 = blk: {
        errdefer n.* = 1;
        break :blk error.A;
    };
    return r catch 0;
}

fn parentheses(n: *u32) ?(u8) {
    errdefer n.* = 0;
    return null;
}

fn vector(n: *u32) @Vector(4, u8) {
    errdefer n.* = 0;
    return @splat(1);
}

// EXPECT: line=62 rule=errdefer-without-error severity=warning message=never runs
// EXPECT: line=67 rule=errdefer-without-error severity=warning message=never runs
// EXPECT: line=8 col=5 end_col=13 rule=errdefer-without-error severity=warning message=never runs
// EXPECT: line=14 rule=errdefer-without-error severity=warning message=never runs
// EXPECT: line=19 rule=errdefer-without-error severity=warning message=never runs
// EXPECT: line=24 rule=errdefer-without-error severity=warning message=never runs
// EXPECT: line=29 rule=errdefer-without-error severity=warning message=never runs
// EXPECT: line=36 rule=errdefer-without-error severity=warning message=never runs
// EXPECT: line=45 rule=errdefer-without-error severity=warning message=never runs
// EXPECT: line=55 rule=errdefer-without-error severity=warning message=never runs
