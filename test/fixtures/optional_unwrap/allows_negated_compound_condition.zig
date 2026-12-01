// Negation and compound conditions that do prove the optional is not null.
// EXPECT: none
pub fn negatedOr(a: ?u8, flag: bool) bool {
    return !(a == null or flag) and a.? == 1;
}

pub fn negatedNotNull(a: ?u8, flag: bool) bool {
    return !(a != null and flag) or a.? == 1;
}

pub fn elseOfOr(a: ?u8, flag: bool) u8 {
    return if (a == null or flag) 0 else a.?;
}

pub fn exitAfterAnd(a: ?u8, b: ?u8) u8 {
    if (!(a != null and b != null)) return 0;
    return a.? + b.?;
}
