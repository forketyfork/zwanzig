// The kind of a number decides which comparisons are possible.
// EXPECT: line=9 rule=divide-by-zero-engine severity=error
// EXPECT: line=16 rule=divide-by-zero-engine severity=error
// EXPECT: line=23 rule=divide-by-zero-engine severity=error
extern fn ease(x: anytype) @import("math").Scalar;

pub fn notANumber(x: f32, n: u32) u32 {
    const zero: u32 = 0;
    if (x != x) return n / zero;
    return 0;
}

pub fn constantAndUnknown(x: f32, n: u32) u32 {
    const zero: u32 = 0;
    const rest = 1 - ease(x);
    if (rest > 0 and rest < 1) return n / zero;
    return 0;
}

pub fn smallerOfTwo(a: u8, b: i32, n: u32) u32 {
    const zero: u32 = 0;
    const lowest = @min(a, b);
    if (lowest < 0) return n / zero;
    return 0;
}
