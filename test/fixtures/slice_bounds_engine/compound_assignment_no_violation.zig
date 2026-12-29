// After a compound assignment, the old value of the index does not count.
// EXPECT: none
pub fn decrementIntoRange() u8 {
    const arr = [_]u8{ 1, 2, 3 };
    var idx: usize = 3;
    idx -= 1;
    return arr[idx];
}

pub fn saturateIntoRange() u8 {
    const arr = [_]u8{ 1, 2, 3 };
    var idx: u8 = 5;
    idx -|= 3;
    return arr[idx];
}

pub fn maskIntoRange() u8 {
    const arr = [_]u8{ 1, 2, 3 };
    var idx: usize = 7;
    idx &= 1;
    return arr[idx];
}

pub fn walkBackwards() u8 {
    const arr = [_]u8{ 1, 2, 3 };
    var idx: usize = arr.len;
    var sum: u8 = 0;
    while (idx > 0) {
        idx -= 1;
        sum +%= arr[idx];
    }
    return sum;
}

pub fn walkBackwardsFromLiteral() u8 {
    const arr = [_]u8{ 1, 2, 3 };
    var idx: usize = 3;
    var sum: u8 = 0;
    while (idx > 0) {
        idx -= 1;
        sum +%= arr[idx];
    }
    return sum;
}

pub fn continueExpression() u8 {
    const arr = [_]u8{ 1, 2, 3 };
    var idx: usize = 0;
    var sum: u8 = 0;
    while (idx < arr.len) : (idx += 1) {
        sum +%= arr[idx];
    }
    return sum;
}

pub fn stepByTwo() u8 {
    const arr = [_]u8{ 1, 2, 3, 4 };
    var idx: usize = 0;
    var sum: u8 = 0;
    while (idx + 1 < arr.len) : (idx += 2) {
        sum +%= arr[idx + 1];
    }
    return sum;
}

pub fn unknownStep(step: usize) u8 {
    const arr = [_]u8{ 1, 2, 3 };
    var idx: usize = 5;
    idx -= step;
    return arr[idx];
}
