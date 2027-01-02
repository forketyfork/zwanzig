// zwanzig-disable: unused-decl
const std = @import("std");

// The flags give more paths than the engine keeps states for a place. The one with the resource
// must not be joined with one without it.

extern fn cond() bool;

pub fn leak(allocator: std.mem.Allocator) !u32 {
    var kept: []u8 = &.{};
    if (cond()) kept = try allocator.alloc(u8, 1);
    var flag0: u32 = 1;
    if (cond()) flag0 = 2;
    var flag1: u32 = 1;
    if (cond()) flag1 = 2;
    var flag2: u32 = 1;
    if (cond()) flag2 = 2;
    var flag3: u32 = 1;
    if (cond()) flag3 = 2;
    var flag4: u32 = 1;
    if (cond()) flag4 = 2;
    var flag5: u32 = 1;
    if (cond()) flag5 = 2;
    var flag6: u32 = 1;
    if (cond()) flag6 = 2;
    var flag7: u32 = 1;
    if (cond()) flag7 = 2;
    return flag0 + flag1 + flag2 + flag3 + flag4 + flag5 + flag6 + flag7;
}

// EXPECT: line=10 rule=store-violations-engine severity=error message=resource leak
