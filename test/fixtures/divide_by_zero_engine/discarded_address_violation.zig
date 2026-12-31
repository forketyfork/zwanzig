// `_ = &x;` makes the compiler accept a `var` that never changes. It gives the address to nobody.
// EXPECT: line=10 rule=divide-by-zero-engine severity=error
// EXPECT: line=18 rule=divide-by-zero-engine severity=error
extern fn more() bool;
extern fn keep(p: *u32) void;

pub fn afterCall(n: u32) u32 {
    var d: u32 = 0;
    _ = &d;
    if (more()) return n / d;
    return 0;
}

pub fn inCondition(n: u32) u32 {
    var d: u32 = 0;
    _ = &d;
    var total: u32 = 0;
    if (more() and n / d > 3) total += 1;
    return total;
}

pub fn givenAway(n: u32) u32 {
    var d: u32 = 0;
    keep(&d);
    if (more()) return n / d;
    return 0;
}
