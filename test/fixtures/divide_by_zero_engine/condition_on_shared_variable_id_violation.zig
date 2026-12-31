// The elements of an array, and a pointer and its pointee, share one variable id. Checks of two of
// them do not contradict each other, so the code after them is reachable.
// EXPECT: line=13 rule=divide-by-zero-engine severity=error message=division by zero
// EXPECT: line=19 rule=divide-by-zero-engine severity=error message=division by zero
// EXPECT: line=29 rule=divide-by-zero-engine severity=error message=division by zero
// EXPECT: line=36 rule=divide-by-zero-engine severity=error message=division by zero
const std = @import("std");

pub fn elementsInAssertion(a: [2]?u8, q: ?u8, d: u8) u8 {
    std.debug.assert(a[0] != null and a[1] == null);
    if (q != null) return 1;
    const zero: u8 = 0;
    return d / zero;
}

pub fn elementsInLoop(a: *[2]?u8, q: ?u8, d: u8) u8 {
    while (a[0] != null and a[1] == null) {
        const zero: u8 = 0;
        if (q == null) return d / zero;
        a[0] = null;
    }
    return 0;
}

pub fn elementsInStatements(a: [3]?u8, d: u8) u8 {
    std.debug.assert(a[0] != null and a[1] != null);
    if (a[2] != null) return 1;
    const zero: u8 = 0;
    return d / zero;
}

pub fn pointee(p: ?*?u8, q: ?u8, d: u8) u8 {
    std.debug.assert(p != null and p.?.* == null);
    if (q != null) return 1;
    const zero: u8 = 0;
    return d / zero;
}
