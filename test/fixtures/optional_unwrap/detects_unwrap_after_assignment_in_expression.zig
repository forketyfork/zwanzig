// The left operand of `+%` runs before the right one and voids the check around both.
// EXPECT: line=6 rule=optional-unwrap message=forced optional unwrap
// EXPECT: line=16 rule=optional-unwrap message=forced optional unwrap
pub fn sibling(p: ?u8, q: ?u8) u8 {
    var a = p;
    return if (a != null) (q orelse blk: {
        a = null;
        break :blk 1;
    }) +% a.? else 0;
}

pub fn between(p: ?u8, b: ?u8) u8 {
    var a = p;
    if (a == null and b == null) return 0;
    if (a != null) {
        a = null;
    }
    const other: u8 = 1;
    return a orelse b.? +% other;
}
