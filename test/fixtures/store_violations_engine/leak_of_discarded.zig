// zwanzig-disable: unused-decl
const std = @import("std");

// `_ = buf;` gives the resource no other name.

extern fn cond() bool;

pub fn endlessLoop(allocator: std.mem.Allocator) !void {
    while (true) {
        const buf = try allocator.alloc(u8, 1);
        _ = buf;
    }
}

pub fn inBlock(allocator: std.mem.Allocator) !void {
    if (cond()) {
        const buf = try allocator.alloc(u8, 1);
        _ = buf;
    }
}

// EXPECT: line=10 rule=store-violations-engine severity=error message=resource leak
// EXPECT: line=17 rule=store-violations-engine severity=error message=resource leak
