// An operand that is evaluated where nothing proves its unwrap is reported, also inside `orelse`,
// a branch of an `if` expression, and a `defer`, whose body runs later.
// EXPECT: line=10 rule=optional-unwrap message=forced optional unwrap
// EXPECT: line=15 rule=optional-unwrap message=forced optional unwrap
// EXPECT: line=20 rule=optional-unwrap message=forced optional unwrap
// EXPECT: line=27 rule=optional-unwrap message=forced optional unwrap
fn use(_: u8) void {}

pub fn itself(a: ?u8) u8 {
    return a orelse a.?;
}

pub fn wrongBranch(a: ?u8, b: ?u8) u8 {
    if (a == null and b == null) return 0;
    return if (a != null) b.? else 0;
}

pub fn deferred(a: ?u8, flag: *bool) void {
    const ready = false;
    defer if (ready) use(a.?);
    flag.* = true;
}

pub fn deferredBlock(a: ?u8, flag: *bool) void {
    const ready = false;
    defer {
        if (ready) use(a.?);
    }
    flag.* = true;
}
