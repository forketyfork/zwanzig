// EXPECT: line=5 rule=stack-escape-engine severity=error
fn bad() []const u32 {
    var buf: [2]u32 = undefined;
    const slice = buf[0..];
    return slice;
}
