// A comparison of an index with a length tells whether the index is out of bounds.
// EXPECT: line=10 rule=slice-bounds-engine severity=error message=definitely
// EXPECT: line=15 rule=slice-bounds-engine severity=error message=definitely
// EXPECT: line=20 rule=slice-bounds-engine severity=error message=definitely
// EXPECT: line=25 rule=slice-bounds-engine severity=error message=definitely
// EXPECT: line=31 rule=slice-bounds-engine severity=error message=definitely
const limit = 4;

pub fn emptySlice(s: []const u8) u8 {
    if (s.len == 0) return s[0];
    return 1;
}

pub fn pastTheEnd(s: []const u8, i: usize) u8 {
    if (i >= s.len) return s[i];
    return s[i];
}

pub fn atTheLength(s: []const u8) u8 {
    return s[s.len];
}

pub fn namedLimit(i: usize) u8 {
    const arr = [_]u8{ 1, 2, 3, 4 };
    if (i == limit) return arr[i];
    return arr[0];
}

pub fn declaredLength(buffer: *const [8]u8, i: usize) u8 {
    if (i < 8) return buffer[i];
    return buffer[i];
}
