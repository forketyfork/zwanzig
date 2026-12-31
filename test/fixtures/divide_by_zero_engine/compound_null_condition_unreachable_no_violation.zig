// `a and b` is true, and `a or b` is false, only when both operands are. A known operand that
// says otherwise makes the edge infeasible, at any depth of the condition.
// EXPECT: none
const std = @import("std");

pub fn trueAnd(p: ?u8, q: ?u8, d: u8) u8 {
    std.debug.assert(p == null);
    if (q != null and p != null) {
        const divisor: u8 = 0;
        return d / divisor;
    }
    return 1;
}

pub fn falseOr(p: ?u8, q: ?u8, d: u8) u8 {
    std.debug.assert(p == null);
    if (q == null or p == null) return 1;
    const divisor: u8 = 0;
    return d / divisor;
}

pub fn nested(a: ?u8, b: ?u8, c: ?u8, p: ?u8, flag: bool, d: u8) u8 {
    std.debug.assert(p == null);
    if ((a != null and b != null) and (c != null and (flag and !(p == null)))) {
        const divisor: u8 = 0;
        return d / divisor;
    }
    return 1;
}
