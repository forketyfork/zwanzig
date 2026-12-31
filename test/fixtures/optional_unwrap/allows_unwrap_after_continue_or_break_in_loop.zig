// A `continue` checks the condition again, and a `break` does not reach the code behind it.

fn next() ?u8 {
    return null;
}

pub fn afterContinue(p: ?u8) u8 {
    var x = p;
    var s: u8 = 0;
    while (x != null) {
        if (s > 3) {
            x = next();
            continue;
        }
        s +%= x.?;
    }
    return s;
}

pub fn afterContinueWithExpression(p: ?u8) u8 {
    var x = p;
    var s: u8 = 0;
    while (x != null) : (x = next()) {
        if (s > 3) {
            x = null;
            continue;
        }
        s +%= x.?;
    }
    return s;
}

pub fn afterBreak(p: ?u8) u8 {
    var x = p;
    var s: u8 = 0;
    while (s < 9) {
        if (x == null) break;
        if (s > 3) {
            x = null;
            break;
        }
        s +%= x.?;
    }
    return s;
}

pub fn inLoopElse(p: ?u8, stop: bool) u8 {
    var x = p;
    while (x == null) {
        x = next();
        if (stop) break;
    } else {
        return x.?;
    }
    return 0;
}

// EXPECT: none
