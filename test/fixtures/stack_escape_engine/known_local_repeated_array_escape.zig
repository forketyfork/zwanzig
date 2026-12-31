// SKIP_FRONTEND: zig_0_17
// `**` on an array gives an array, which the local holds. Zig 0.17 has no such operator.
fn repeatedElement(index: usize) *const u8 {
    var buf = [_]u8{0} ** 64;
    buf[index] = 1;
    return &buf[0];
}

// EXPECT: line=6 rule=stack-escape-engine severity=error
