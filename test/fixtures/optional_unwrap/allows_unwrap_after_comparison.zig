// A value that equals a number, a bool or an enum field is not null, and a flag that is a part of
// the check counts.
// EXPECT: none
const std = @import("std");
const Mode = enum { fast, slow };

pub fn number(x: ?u8) u8 {
    if (x != 5) return 0;
    const value = x.?;
    return value;
}

pub fn field(mode: ?Mode) bool {
    std.debug.assert(mode == .fast);
    const value = mode.?;
    return value == .slow;
}

pub fn flag(strict: bool, x: ?u8) u8 {
    if (strict and x == null) return 0;
    if (strict) return x.?;
    return 1;
}

pub fn deadBranch(x: ?u8) u8 {
    const enabled = false;
    if (enabled) {
        const value = x.?;
        return value;
    }
    return 0;
}
