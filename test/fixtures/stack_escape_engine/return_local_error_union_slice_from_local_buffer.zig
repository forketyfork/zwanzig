// EXPECT: line=4 rule=stack-escape-engine severity=error
fn bad() ![]const u32 {
    var buf: [2]u32 = undefined;
    return buf[0..];
}
