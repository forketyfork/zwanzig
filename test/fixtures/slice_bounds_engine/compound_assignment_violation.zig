// A compound assignment gives the index the computed value.
// EXPECT: line=10 rule=slice-bounds-engine severity=error end_col=20 message=definitely out of bounds
// EXPECT: line=17 rule=slice-bounds-engine severity=error message=definitely out of bounds
// EXPECT: line=24 rule=slice-bounds-engine severity=error message=definitely out of bounds
// EXPECT: line=33 rule=slice-bounds-engine severity=error message=definitely out of bounds
pub fn incrementPastEnd() u8 {
    const arr = [_]u8{ 1, 2, 3 };
    var idx: usize = 2;
    idx += 1;
    return arr[idx];
}

pub fn multiplyPastEnd() u8 {
    const arr = [_]u8{ 1, 2, 3 };
    var idx: u32 = 2;
    idx *= 2;
    return arr[idx];
}

pub fn wrapBelowZero() u8 {
    const arr = [_]u8{ 1, 2, 3 };
    var idx: u8 = 0;
    idx -%= 1;
    return arr[idx];
}

pub fn afterLoopSetup(items: []const u8) u8 {
    const arr = [_]u8{ 1, 2, 3 };
    var idx: usize = 1;
    idx += 4;
    var sum: u8 = 0;
    for (items) |item| {
        sum +%= item +% arr[idx];
    }
    return sum;
}
