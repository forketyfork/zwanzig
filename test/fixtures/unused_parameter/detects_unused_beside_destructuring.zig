// EXPECT: line=3 rule=unused-parameter message=Unused parameter 'unused_param'
// A destructured name does not count as a use of a parameter.
fn f(unused_param: u32, n: u32) u32 {
    const a, const b = .{ n, 1 };
    return a + b;
}
