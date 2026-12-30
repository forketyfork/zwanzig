// EXPECT: line=34 rule=stack-escape-engine severity=error
pub fn comptimeVar(comptime n: usize) *const [n]u8 {
    comptime var array: [n]u8 = undefined;
    for (&array, 0..) |*item, i| item.* = @intCast(i);
    return &array;
}

pub fn comptimeVarSlice(comptime n: usize) []const u8 {
    comptime var array: [n]u8 = undefined;
    for (&array, 0..) |*item, i| item.* = @intCast(i);
    return array[0..];
}

pub fn comptimeVarElement(comptime n: usize) *const u8 {
    comptime var array: [n]u8 = undefined;
    for (&array, 0..) |*item, i| item.* = @intCast(i);
    return &array[0];
}

pub fn comptimeBlock(comptime n: usize) *const [n]u8 {
    comptime {
        var array: [n]u8 = undefined;
        for (&array, 0..) |*item, i| item.* = @intCast(i);
        return &array;
    }
}

pub fn runtimeVar(comptime n: usize) *const [n]u8 {
    comptime {
        var table: [n]u8 = undefined;
        table[0] = 1;
    }
    var array: [n]u8 = undefined;
    return &array;
}
