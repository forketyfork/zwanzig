// The first round can leave the loop before the sum changes. The path where the sum is not known
// gets behind the loop too, and must not hide the one where it is zero.

extern fn cond() bool;
extern fn next() u32;

pub fn withBreak(items: []const u32) u32 {
    if (items.len == 0) return 1;
    var total: u32 = 0;
    for (items) |x| {
        if (x == 3) break;
        total += x;
    }
    return 1 / total;
}

pub fn withContinue() u32 {
    var total: u32 = 0;
    for (0..4) |_| {
        if (cond()) continue;
        total += next();
    }
    return 1 / total;
}

// EXPECT: line=14 rule=divide-by-zero-engine severity=warning message=possible
// EXPECT: line=23 rule=divide-by-zero-engine severity=warning message=possible
