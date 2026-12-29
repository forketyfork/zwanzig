// Test: a division by a zero constant in the value of a labeled break
// EXPECT: rule=divide-by-zero-engine severity=error message=division

pub fn bad(dividend: usize) usize {
    const zero: usize = 0;
    return blk: {
        break :blk dividend / zero;
    };
}
