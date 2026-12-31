// A compound condition does not void what an earlier check proved, and gives a fact for each of
// its operands however many there are.
// EXPECT: none
const std = @import("std");

pub fn afterFalseAnd(p: ?u8, q: ?u8) !u8 {
    try std.testing.expect(p != null);
    if (p != null and q != null) return 1;
    return p.?;
}

pub fn fiveOperands(a: ?u8, b: ?u8, c: ?u8, d: ?u8, e: ?u8) u8 {
    if (a != null and b != null and c != null and d != null and e != null) {
        const first = a.?;
        return first +% b.? +% c.? +% d.? +% e.?;
    }
    return 0;
}

pub fn besideOtherOperands(a: ?u8, b: ?u8, flag: bool, n: u8) u8 {
    if ((a != null and flag) and !(b == null or n == 3)) {
        const first = a.?;
        return first +% b.?;
    }
    return 0;
}

pub fn compoundAssertion(a: ?u8, b: ?u8) u8 {
    std.debug.assert(a != null and b != null);
    return a.? +% b.?;
}

pub fn negatedAssertion(a: ?u8, b: ?u8) !u8 {
    try std.testing.expect(!(a == null or b == null));
    return a.? +% b.?;
}
