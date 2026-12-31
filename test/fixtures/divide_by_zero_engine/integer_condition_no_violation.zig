// A comparison rules out zero, or makes the path impossible. A limit that says nothing about zero
// is no reason for a report.
// EXPECT: none
const std = @import("std");
extern fn change(p: *u32) void;

pub fn deadBranch(n: u32) u32 {
    const i: u32 = 0;
    if (i != 0) return n / i;
    return 0;
}

pub fn deadAfterReturn(n: u32) u32 {
    const i: u32 = 0;
    if (i == 0) return 0;
    return n / i;
}

pub fn shortCircuit(n: u32) bool {
    const d: u32 = 0;
    return d != 0 and n / d > 1;
}

pub fn shortCircuitOr(n: u32) bool {
    const d: u32 = 0;
    return d == 0 or n / d > 1;
}

pub fn ifExpression(n: u32) u32 {
    const d: u32 = 0;
    return if (d > 0) n / d else 0;
}

pub fn emptyRange(n: u32) u32 {
    const count: u32 = 0;
    var sum: u32 = 0;
    for (0..count) |_| sum += n / count;
    return sum;
}

pub fn onlyAnUpperLimit(n: u32) u32 {
    if (n < 10) return 100 / n;
    return 0;
}

pub fn unsignedAtLeastZero(n: u32) u32 {
    if (n >= 0) return 100 / n;
    return 0;
}

pub fn everyOperator(x: i32) i32 {
    if (x == 7) return @divTrunc(10, x);
    if (x > 0) return @divTrunc(10, x);
    if (x < 0) return @divTrunc(10, x);
    return 0;
}

pub fn twoChecks(x: i32) i32 {
    if (x < 0) return 0;
    if (x == 0) return 1;
    return @divTrunc(10, x);
}

pub fn loopCondition(n: u32) u32 {
    var x = n;
    var sum: u32 = 0;
    while (x > 0) : (x -= 1) sum += 100 / x;
    return sum;
}

pub fn prongs(x: u8) u8 {
    return switch (x) {
        1...9 => 10 / x,
        10, 20 => 10 / x,
        0 => 0,
        else => 10 / x,
    };
}

pub fn assignedInOperandBefore(p: *u32, n: u32) u32 {
    p.* = 0;
    change(p);
    return n / p.*;
}

pub fn changedInCondition(n: u32) bool {
    var d: u32 = 0;
    return set(&d) and n / d > 1;
}

fn set(p: *u32) bool {
    p.* = 5;
    return true;
}

pub fn float(x: f32) f32 {
    if (x == 0) return 1 / x;
    return 0;
}
