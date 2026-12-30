// EXPECT: line=4 rule=stack-escape-engine severity=error
fn bad() *[2]u32 {
    var buf: [2]u32 = undefined;
    return &buf;
}
