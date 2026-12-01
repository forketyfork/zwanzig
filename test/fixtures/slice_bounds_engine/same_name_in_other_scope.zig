// A name refers to the declaration whose scope holds the use, not to a same-named local of another function or block.
// EXPECT: none
pub fn other() u8 {
    var buf: [4]u8 = .{ 1, 2, 3, 4 };
    buf[0] = 5;
    return buf[0];
}

pub fn parameter(buf: []const u8) u8 {
    return buf[10];
}

pub fn capture(lists: []const []const u8) u8 {
    {
        const items = [_]u8{ 1, 2 };
        _ = items;
    }
    var sum: u8 = 0;
    for (lists) |items| {
        sum +%= items[10];
    }
    return sum;
}
