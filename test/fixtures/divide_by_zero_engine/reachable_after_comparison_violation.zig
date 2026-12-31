// These conditions look impossible, and are not.
// EXPECT: line=12 rule=divide-by-zero-engine severity=error
// EXPECT: line=23 rule=divide-by-zero-engine severity=error
// EXPECT: line=31 rule=divide-by-zero-engine severity=error
// EXPECT: line=46 rule=divide-by-zero-engine severity=error
// EXPECT: line=54 rule=divide-by-zero-engine severity=error
extern fn change(p: *u32) void;

pub fn floatBetweenIntegers(x: f32, d: u32) u32 {
    if (x > 0 and x < 1) {
        const zero: u32 = 0;
        return d / zero;
    }
    return 0;
}

pub fn changedByCall(p: *u32, d: u32) u32 {
    if (p.* != 0) return 0;
    change(p);
    if (p.* != 0) {
        const zero: u32 = 0;
        change(p);
        return d / zero;
    }
    return 0;
}

pub fn beyondSixtyFourBits(x: u64, d: u32) u32 {
    if (x > 9223372036854775807) {
        const zero: u32 = 0;
        return d / zero;
    }
    return 0;
}

const Mode = enum {
    fast,
    slow,
    pub const default: Mode = .fast;
};

pub fn twoNamesForOneValue(mode: Mode, d: u32) u32 {
    if (mode != .default) return 0;
    if (mode == .fast) {
        const zero: u32 = 0;
        return d / zero;
    }
    return 1;
}

pub fn elementsOfAnArray(a: [2]u32, d: u32) u32 {
    if (a[0] == 0 and a[1] == 1) {
        const zero: u32 = 0;
        return d / zero;
    }
    return 1;
}
