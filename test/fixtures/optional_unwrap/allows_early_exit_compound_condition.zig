// Leaving the block when any operand of an `or` is null makes every later unwrap safe.
// EXPECT: none
pub fn sum(a: ?u8, b: ?u8, wide: bool) ?u16 {
    return blk: {
        if (a == null or b == null) break :blk null;
        if (wide) break :blk @as(u16, a.?) + b.?;
        break :blk a.? | b.?;
    };
}
