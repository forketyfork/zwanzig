// `a == null and b == null` is false when `a` is not null, or when `a` is null and `b` is not. In
// the second case `b` can be unwrapped, and `a orelse b.?` gets to `b.?` only then.
// EXPECT: none
pub fn inOrelse(a: ?u8, b: ?u8) ?u8 {
    if (a == null and b == null) return null;
    return a orelse b.?;
}

pub fn inElse(a: ?u8, b: ?u8) u8 {
    if (a == null and b == null) return 0;
    return if (a != null) a.? else b.?;
}

pub fn insideTrueOr(a: ?u8, b: ?u8) u8 {
    if (a != null or b != null) {
        return a orelse b.?;
    }
    return 0;
}

pub fn allCombinations(a: ?u8, b: ?u8) u8 {
    if (a != null and b == null) return 1;
    if (a == null and b == null) return 2;
    if (a == null and b != null) return 3;
    const sum = a.? +% b.?;
    return sum;
}

pub fn elseChain(a: ?u8, b: ?u8) u8 {
    const sum = if (a == null and b == null) 0 else if (a != null and b == null) a.? else if (a == null and b != null) b.? else a.? +% b.?;
    return sum;
}

pub fn threeInOrelse(a: ?u8, b: ?u8, c: ?u8) u8 {
    if (a == null and b == null and c == null) return 0;
    return a orelse b orelse c.?;
}

pub fn otherElement(a: [2]?u8) u8 {
    var n: u8 = 0;
    if (a[0] == null) return 0;
    if (a[1] == null) n = 1;
    return a[0].? +% n;
}
