// EXPECT: line=10 rule=stack-escape-engine severity=error
fn mixed(comptime n: usize, runtime: bool) *const [n]u8 {
    comptime {
        var table: [n]u8 = undefined;
        for (&table, 0..) |*item, i| item.* = @intCast(i);
        if (n == 0) return &table;
    }
    var scratch: [n]u8 = undefined;
    _ = runtime;
    return &scratch;
}
