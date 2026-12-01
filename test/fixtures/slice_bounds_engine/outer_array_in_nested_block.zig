// The array of an enclosing block is visible in nested blocks.
// EXPECT: line=7 rule=slice-bounds-engine severity=error message=out of bounds
pub fn nested(flag: bool) u8 {
    const data = [_]u8{ 1, 2, 3 };
    if (flag) {
        {
            return data[7];
        }
    }
    return 0;
}
