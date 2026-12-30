// EXPECT: none
pub fn sequence(comptime n: usize) *const [n]u8 {
    comptime var array: [n]u8 = undefined;
    for (&array, 0..) |*item, i| item.* = @intCast(i);
    return &array;
}
