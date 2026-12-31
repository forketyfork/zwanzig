// `a == null and b == null` is false also when only one of them is not null, so it guards neither.
// EXPECT: line=8 rule=optional-unwrap message=forced optional unwrap
// EXPECT: line=13 rule=optional-unwrap message=forced optional unwrap
// EXPECT: line=22 rule=optional-unwrap message=forced optional unwrap
const std = @import("std");
pub fn afterFalseAnd(a: ?u8, b: ?u8) u8 {
    if (a == null and b == null) return 0;
    return a.?;
}

pub fn insideTrueOr(a: ?u8, b: ?u8) u8 {
    if (a != null or b != null) {
        const first = a.?;
        return first;
    }
    return 0;
}

pub fn undecidedAssertion(a: ?u8, b: ?u8) u8 {
    std.debug.assert(a != null or b != null);
    const other = b orelse 0;
    return a.? +% other;
}
