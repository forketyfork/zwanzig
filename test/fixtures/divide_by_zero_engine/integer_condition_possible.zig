// EXPECT: line=6 rule=divide-by-zero-engine severity=warning message=possible
// EXPECT: line=12 rule=divide-by-zero-engine severity=warning message=possible
// A check that allows zero makes a possible division by zero.
pub fn checkAllowsZero(x: i32) i32 {
    if (x < 0) return 0;
    return @divTrunc(10, x);
}

pub fn checkAllowsOne(n: u32) u32 {
    if (n < 1) return 0;
    if (n > 5) return 1;
    return 10 / (n - 1);
}
