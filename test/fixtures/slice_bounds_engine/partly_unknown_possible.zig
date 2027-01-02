// EXPECT: line=8 rule=slice-bounds-engine severity=error confidence=possible message=may be
// The index is too large on one path and not known on the other.

pub fn unknownOnTheOtherPath(c: bool, n: usize) u8 {
    const arr = [_]u8{ 1, 2, 3 };
    var i: usize = n;
    if (c) i = 10;
    return arr[i];
}
