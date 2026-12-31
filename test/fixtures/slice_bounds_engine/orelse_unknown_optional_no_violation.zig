// EXPECT: none

// The value of the optional is not known, so the other side is only one of the possible values.

pub fn index(maybe: ?usize) u8 {
    const items = [_]u8{ 1, 2 };
    const i = maybe orelse 7;
    return items[i];
}

pub fn text(maybe: ?[]const u8) u8 {
    const s = maybe orelse "ab";
    return s[4];
}
