// Test: a null check guards an unwrap in the value of a labeled break and in a range bound
// EXPECT: none
pub fn pick(value: ?u8) u8 {
    if (value == null) return 0;
    return blk: {
        break :blk value.?;
    };
}

pub fn sum(count: ?usize) usize {
    if (count == null) return 0;
    var total: usize = 0;
    for (0..count.?) |i| total += i;
    return total;
}
