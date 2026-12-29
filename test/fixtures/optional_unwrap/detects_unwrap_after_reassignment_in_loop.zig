// An assignment later in a loop body runs before the unwrap of the next iteration.
// EXPECT: line=14 rule=optional-unwrap message=forced optional unwrap
// EXPECT: line=25 rule=optional-unwrap message=forced optional unwrap
// EXPECT: line=38 rule=optional-unwrap message=forced optional unwrap
fn next() ?u8 {
    return null;
}

fn afterEarlyReturn(p: ?u8, count: usize) u8 {
    var x = p;
    var sum: u8 = 0;
    if (x == null) return 0;
    for (0..count) |_| {
        sum +%= x.?;
        x = next();
    }
    return sum;
}

fn insideIf(p: ?u8, count: usize) u8 {
    var x = p;
    var sum: u8 = 0;
    if (x != null) {
        for (0..count) |_| {
            sum +%= x.?;
            x = next();
        }
    }
    return sum;
}

fn afterAssert(p: ?u8, count: usize) u8 {
    var x = p;
    var sum: u8 = 0;
    @import("std").debug.assert(x != null);
    var i: usize = 0;
    while (i < count) : (i += 1) {
        sum +%= x.?;
        x = next();
    }
    return sum;
}
