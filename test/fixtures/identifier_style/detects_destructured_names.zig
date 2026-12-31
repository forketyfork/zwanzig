// EXPECT: line=6 col=11 rule=identifier-style message=constant 'sumValue' should use snake_case
// EXPECT: line=6 col=27 rule=identifier-style message=constant 'overflowBit' should use snake_case
// EXPECT: line=7 col=11 rule=identifier-style message=constant 'minValue' should use snake_case
// EXPECT: line=7 col=27 rule=identifier-style message=constant 'maxValue' should use snake_case
pub fn run(a: u8, b: u8) void {
    const sumValue, const overflowBit = @addWithOverflow(a, b);
    const minValue, const maxValue = .{ 1, 2 };
    const Small, const Large = .{ u8, u64 };
    _ = .{ sumValue, overflowBit, minValue, maxValue, Small, Large };
}
