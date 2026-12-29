// Test: a parameter used as a range bound, as the value of a labeled break or as an array length is used
// EXPECT: none
pub fn count(n: usize) usize {
    var total: usize = 0;
    for (0..n) |i| total += i;
    return total;
}

pub fn pick(flag: bool, value: u32) u32 {
    return blk: {
        if (flag) break :blk value;
        break :blk 0;
    };
}

pub fn zeroes(comptime len: usize) [len]u8 {
    var buffer: [len]u8 = undefined;
    @memset(&buffer, 0);
    return buffer;
}

pub fn buffer(comptime size: usize) void {
    var bytes: [size]u8 = undefined;
    _ = &bytes;
}
