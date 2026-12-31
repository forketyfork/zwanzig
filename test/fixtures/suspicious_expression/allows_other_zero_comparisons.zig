// EXPECT: none
const std = @import("std");
const assert = std.debug.assert;

fn signed(i: i32) bool {
    return i >= 0;
}

fn float(x: f32) bool {
    return x < 0;
}

fn positive(i: u32) bool {
    return i > 0 and 0 < i + 1;
}

fn generic(comptime T: type, x: T) bool {
    return x >= 0;
}

// States the range of the value for the reader.
fn asserted(i: u32) void {
    assert(i >= 0);
    std.debug.assert(i >= 0 and i < 10);
}

// The result has the wider type of the two.
fn widened(a: ?u32, b: i64) bool {
    const v = a orelse b;
    return (a orelse b) >= 0 or v < 0;
}
