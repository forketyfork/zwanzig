// A call does not change a variable whose address it cannot have, and a function does not write
// through a pointer to const.
// EXPECT: line=17 rule=divide-by-zero-engine severity=error message=division by zero
// EXPECT: line=24 rule=divide-by-zero-engine severity=error message=division by zero
// EXPECT: line=31 rule=divide-by-zero-engine severity=error message=division by zero
// EXPECT: line=42 rule=divide-by-zero-engine severity=error message=division by zero
// EXPECT: line=55 rule=divide-by-zero-engine severity=error message=division by zero
extern fn nothing() void;
extern fn next() ?u8;
extern fn set(p: *bool) void;
extern fn read(p: *const u8) u8;

pub fn unrelatedCall() u8 {
    var x: u8 = 1;
    x = 0;
    nothing();
    return 10 / x;
}

pub fn pointerToConst() u8 {
    var x: u8 = 1;
    x = 0;
    _ = read(&x);
    return 10 / x;
}

pub fn blockThatLeaves(o: ?u8) u8 {
    var x: u8 = 1;
    x = 0;
    const y = o orelse { x = 5; return x; };
    return y / x;
}

/// The call can set the flag, so the branch is reachable.
pub fn flagSetByCall(d: u8) u8 {
    var ok = false;
    set(&ok);
    if (!ok) return 0;
    if (ok) {
        const zero: u8 = 0;
        nothing();
        return d / zero;
    }
    return 1;
}

/// Each iteration declares new variables, so the checks of the last one say nothing.
pub fn declaredAgain(d: u8) u8 {
    while (true) {
        const first = next();
        if (first == null) continue;
        const second = next();
        if (second != null) continue;
        const zero: u8 = 0;
        return d / zero;
    }
}
