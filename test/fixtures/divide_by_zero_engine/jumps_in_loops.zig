// A path that sets the divisor to zero and then leaves or restarts the loop does not divide.

pub fn safe(limit: u32, stop: bool) u32 {
    var divisor: u32 = 4;
    while (true) {
        if (stop) {
            divisor = 0;
            break;
        }
        return limit / divisor;
    }
    return limit;
}

pub fn labeled(limit: u32, stop: bool) u32 {
    const quotient = blk: {
        var divisor: u32 = 0;
        if (stop) break :blk 0;
        divisor = 2;
        break :blk limit / divisor;
    };
    return quotient;
}

pub fn unsafe(limit: u32, stop: bool) u32 {
    var divisor: u32 = 4;
    while (true) {
        if (stop) {
            divisor = 0;
            break;
        }
    }
    return limit / divisor;
}

// EXPECT: line=33 rule=divide-by-zero-engine severity=error
