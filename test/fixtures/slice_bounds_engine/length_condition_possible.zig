// A check that allows the index that is one too large.
// EXPECT: line=9 rule=slice-bounds-engine message=may be
// EXPECT: line=16 rule=slice-bounds-engine message=may be
// EXPECT: line=22 rule=slice-bounds-engine message=may be
// EXPECT: line=26 rule=slice-bounds-engine message=may be
pub fn loopRunsOnceTooOften(s: []const u8) u32 {
    var i: usize = 0;
    var sum: u32 = 0;
    while (i <= s.len) : (i += 1) sum += s[i];
    return sum;
}

pub fn wrongLimit(i: usize) u8 {
    const arr = [_]u8{ 1, 2, 3 };
    if (i > arr.len) return 0;
    return arr[i];
}

pub fn endOfTheText(s: []const u8) u8 {
    var i: usize = 0;
    while (i < s.len and s[i] == ' ') i += 1;
    return s[i];
}

pub fn tooFewElements(s: []const u8) u8 {
    if (s.len >= 16) return s[16];
    return 0;
}
