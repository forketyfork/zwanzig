// `@TypeOf` does not evaluate its operand, so an out-of-bounds index there never runs.
// EXPECT: none
pub fn inAnnotation() u8 {
    const a = [_]u8{ 1, 2, 3 };
    const result: @TypeOf(a[5]) = 1;
    return result;
}

pub fn inExpression() usize {
    const a = [_]u8{ 1, 2, 3 };
    return @sizeOf(@TypeOf(a[5]));
}
