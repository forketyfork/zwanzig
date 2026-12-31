// A `break` leaves the loop while the variable is null, and the `else` does not run.

pub fn afterLoop(p: ?u8, stop: bool) u8 {
    var x = p;
    while (x != null) {
        if (stop) {
            x = null;
            break;
        }
    }
    return x.?;
}

pub fn afterLoopWithElse(p: ?u8, stop: bool) u8 {
    var x = p;
    while (x == null) {
        if (stop) break;
        x = 1;
    } else {
        return 0;
    }
    return x.?;
}

// EXPECT: line=11 rule=optional-unwrap
// EXPECT: line=22 rule=optional-unwrap
