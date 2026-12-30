// EXPECT: line=8 rule=stack-escape-engine severity=error
fn mixed(comptime n: usize) *const [n]u8 {
    comptime {
        var buf: [n]u8 = undefined;
        if (n == 0) return &buf;
    }
    var buf: [n]u8 = undefined;
    return &buf;
}
