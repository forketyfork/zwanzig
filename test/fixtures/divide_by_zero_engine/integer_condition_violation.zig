// A comparison tells the value of a number on both of its edges.
// EXPECT: line=18 rule=divide-by-zero-engine severity=error
// EXPECT: line=24 rule=divide-by-zero-engine severity=error
// EXPECT: line=29 rule=divide-by-zero-engine severity=error
// EXPECT: line=34 rule=divide-by-zero-engine severity=error
// EXPECT: line=39 rule=divide-by-zero-engine severity=error
// EXPECT: line=43 rule=divide-by-zero-engine severity=error
// EXPECT: line=51 rule=divide-by-zero-engine severity=error
// EXPECT: line=56 rule=divide-by-zero-engine severity=error
// EXPECT: line=61 rule=divide-by-zero-engine severity=error
// EXPECT: line=69 rule=divide-by-zero-engine severity=error
// EXPECT: line=73 rule=divide-by-zero-engine severity=error
const std = @import("std");
const none = 0;

pub fn inBranch(x: i32) i32 {
    if (x == 0) {
        return @mod(10, x);
    }
    return 0;
}

pub fn literalOnTheLeft(x: i32) i32 {
    if (0 == x) return @divTrunc(10, x);
    return 0;
}

pub fn namedConstant(x: i32) i32 {
    if (x == none) return @divTrunc(10, x);
    return 0;
}

pub fn inElse(x: i32) i32 {
    if (x != 0) return 1 else return @divTrunc(10, x);
}

pub fn unsignedAndNotPositive(x: u32) u32 {
    if (x > 0) return 1;
    return 10 / x;
}

pub fn withOffset(x: u32) u32 {
    if (x + 1 == 1) return 10 / x;
    return 0;
}

pub fn afterLoop(n: u32) u32 {
    var x = n;
    var sum: u32 = 0;
    while (x != 0) : (x -= 1) sum += 100 / x;
    return sum / x;
}

pub fn asserted(x: u32) u32 {
    std.debug.assert(x == 0);
    return 10 / x;
}

pub fn prong(x: u32) u32 {
    switch (x) {
        0 => return 10 / x,
        else => return 10 / x,
    }
}

pub fn equalToZero(x: u32) u32 {
    const y: u32 = 0;
    if (x != y) return 1;
    return 10 / x;
}

pub fn throughPointer(p: *u32) u32 {
    if (p.* == 0) return 10 / p.*;
    return 0;
}
