// When `a and b` is false, or `a or b` is true, one operand decided it, but not which one. The
// code on that edge is reachable also when one operand is known.
// EXPECT: line=12 rule=divide-by-zero-engine severity=error message=division by zero
// EXPECT: line=19 rule=divide-by-zero-engine severity=error message=division by zero
// EXPECT: line=28 rule=divide-by-zero-engine severity=error message=division by zero
const std = @import("std");

pub fn afterFalseAnd(p: ?u8, q: ?u8, d: u8) u8 {
    if (p == null) return 0;
    if (p != null and q != null) return 1;
    const divisor: u8 = 0;
    return d / divisor;
}

pub fn insideTrueOr(p: ?u8, q: ?u8, d: u8) u8 {
    std.debug.assert(p != null);
    if (p == null or q == null) {
        const divisor: u8 = 0;
        return d / divisor;
    }
    return 1;
}

pub fn insideNegatedAnd(p: ?u8, q: ?u8, d: u8) u8 {
    std.debug.assert(p != null);
    if (!(p != null and q != null)) {
        const divisor: u8 = 0;
        return d / divisor;
    }
    return 1;
}
