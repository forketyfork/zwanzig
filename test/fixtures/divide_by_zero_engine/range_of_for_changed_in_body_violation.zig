// The range of a `for` is evaluated once. That it is not empty says nothing about a variable that
// the body changes.
// CONFIG: {"use_widening": false}
// EXPECT: line=10 rule=divide-by-zero-engine severity=warning message=possible
// EXPECT: line=19 rule=divide-by-zero-engine severity=error
pub fn changedAfterUse(n: u32) u32 {
    var total: u32 = 0;
    var count: u32 = 3;
    for (0..count) |_| {
        total += n / count;
        count = 0;
    }
    return total;
}

pub fn checkedInBody(n: u32, start: u32) u32 {
    var count = start;
    for (0..count) |_| {
        if (count == 0) return n / count;
        count -= 1;
    }
    return 0;
}
