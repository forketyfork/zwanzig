// The variable starts with `null`, and code gives it a value before the check.
// EXPECT: line=15 rule=divide-by-zero-engine severity=error
// EXPECT: line=25 rule=divide-by-zero-engine severity=error
// EXPECT: line=35 rule=divide-by-zero-engine severity=error

extern fn next() ?u8;
extern fn fill(target: *?u8) void;
extern fn cond() bool;

pub fn changedInLoop(d: u8) u8 {
    var q: ?u8 = null;
    while (cond()) q = next();
    if (q != null) {
        const zero: u8 = 0;
        return d / zero;
    }
    return 0;
}

pub fn changedThroughPointer(d: u8) u8 {
    var q: ?u8 = null;
    fill(&q);
    if (q) |_| {
        const zero: u8 = 0;
        return d / zero;
    }
    return 0;
}

// The payload of the error union is null, and the body runs.
pub fn nullInErrorUnion(d: u8) u8 {
    const q: anyerror!?u8 = null;
    if (q) |_| {
        const zero: u8 = 0;
        return d / zero;
    } else |_| return 1;
}
