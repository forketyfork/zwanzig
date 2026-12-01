// A flag guards the unwrap only when it is a `const` of an enclosing block and it proves the check.
// EXPECT: line=8 rule=optional-unwrap message=forced optional unwrap
// EXPECT: line=15 rule=optional-unwrap message=forced optional unwrap
// EXPECT: line=20 rule=optional-unwrap message=forced optional unwrap
// EXPECT: line=26 rule=optional-unwrap message=forced optional unwrap
pub fn flagMayBeTrueWithNull(a: ?u8, row: usize) u8 {
    const on = a != null or row == 0;
    if (on) return a.?;
    return 0;
}

pub fn varFlag(a: ?u8) u8 {
    var on = a != null;
    on = !on;
    if (on) return a.?;
    return 0;
}

pub fn parameterFlag(a: ?u8, on: bool) u8 {
    if (on) return a.?;
    return 0;
}

pub fn wrongPolarity(a: ?u8) u8 {
    const missing = a == null;
    if (missing) return a.?;
    return 0;
}
