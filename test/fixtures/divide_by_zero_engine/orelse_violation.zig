// `x orelse 0` is zero when `x` is null, whatever is known about the payload.
// EXPECT: line=6 rule=divide-by-zero-engine severity=error
// EXPECT: line=14 rule=divide-by-zero-engine severity=warning message=possible
// EXPECT: line=18 rule=divide-by-zero-engine severity=warning message=possible
pub fn isNull(n: u32, x: ?u32) u32 {
    if (x == null) return n / (x orelse 0);
    return 0;
}

pub fn payloadIsChecked(n: u32, x: ?u32) u32 {
    if (x) |value| {
        if (value == 0) return 0;
    }
    return n / (x orelse 0);
}

pub fn unknown(n: u32, x: ?u32) u32 {
    return n / (x orelse 0);
}

pub fn isNotNull(n: u32, x: ?u32) u32 {
    if (x == null) return 0;
    return n / (x orelse 0);
}

pub fn otherIsNotZero(n: u32, x: ?u32) u32 {
    return n / (x orelse 1);
}

pub fn leaves(n: u32, x: ?u32) u32 {
    return n / (x orelse return 0);
}
