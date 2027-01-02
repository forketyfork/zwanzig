// A variable that is set to `null` is null, so the code behind a check for a value cannot run.

pub fn initialized(d: u8) u8 {
    const q: ?u8 = null;
    if (q != null) {
        const zero: u8 = 0;
        return d / zero;
    }
    return 0;
}

pub fn assigned(d: u8) u8 {
    var q: ?u8 = 1;
    q = null;
    if (q) |_| {
        const zero: u8 = 0;
        return d / zero;
    }
    return 0;
}

pub fn cast(d: u8) u8 {
    const q = @as(?u8, null);
    if (q != null) {
        const zero: u8 = 0;
        return d / zero;
    }
    return 0;
}

// EXPECT: none
