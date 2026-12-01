// A lazy initialization guards compound assignments to the unwrapped value in a block of three statements.
// EXPECT: none
pub fn parse(bytes: []const u8) ?usize {
    var result: ?usize = null;
    for (bytes) |byte| {
        if (result == null) result = 0;
        result.? *= 10;
        result.? += byte - '0';
    }
    return result;
}
