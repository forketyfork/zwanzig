// The condition of a loop with a capture asks for a payload. It is not a bool.
// EXPECT: line=10 rule=divide-by-zero-engine severity=error
// EXPECT: line=22 rule=divide-by-zero-engine severity=error
extern fn next(i: u32) ?u32;

pub fn inBody(n: u32) u32 {
    const zero: u32 = 0;
    var current: ?u32 = 0;
    while (current) |i| {
        if (n == 3) return n / zero;
        current = next(i);
    }
    return 0;
}

pub fn afterLoop(n: u32) u32 {
    const zero: u32 = 0;
    var current: ?u32 = 5;
    while (current) |_| {
        current = null;
    }
    return n / zero;
}
