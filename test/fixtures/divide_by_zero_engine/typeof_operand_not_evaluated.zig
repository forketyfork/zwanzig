// `@TypeOf` does not evaluate its operand, so a zero divisor there never runs.
// EXPECT: none
pub fn inAnnotation() i32 {
    const result: @TypeOf(@as(i32, 1) / @as(i32, 0)) = 1;
    return result;
}

pub fn inExpression() usize {
    return @sizeOf(@TypeOf(@as(i32, 1) / @as(i32, 0)));
}
