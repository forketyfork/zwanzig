// An assertion that agrees with what is known about a variable adds to it and voids nothing.
// EXPECT: line=9 rule=divide-by-zero-engine severity=error message=division by zero
// EXPECT: line=15 rule=divide-by-zero-engine severity=error message=division by zero
const std = @import("std");

pub fn equality(d: u8) !u8 {
    const divisor: u8 = 0;
    try std.testing.expectEqual(0, divisor);
    return d / divisor;
}

pub fn nullCheck(d: u8) u8 {
    const divisor: ?u8 = 0;
    std.debug.assert(divisor != null);
    return d / divisor.?;
}
