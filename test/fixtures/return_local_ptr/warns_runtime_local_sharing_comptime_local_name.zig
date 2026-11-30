// EXPECT: line=8 rule=return-local-ptr severity=warning
fn mixed(comptime n: usize) *const [n]u8 {
    comptime {
        var buf: [n]u8 = undefined;
        if (n == 0) return &buf;
    }
    var buf: [n]u8 = undefined;
    return &buf;
}
