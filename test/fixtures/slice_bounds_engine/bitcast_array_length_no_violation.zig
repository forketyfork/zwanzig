// @bitCast reinterprets an array, so the length of its operand says nothing about the result.
// EXPECT: none
pub fn mix(input: []const u8, secret: []const u8) u64 {
    const blk: [4]u64 = @bitCast([_][16]u8{ input[0..16].*, secret[0..16].* });
    return blk[3];
}
