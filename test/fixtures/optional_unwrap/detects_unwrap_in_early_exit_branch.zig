// The branch that leaves the block runs when the optional may be null, so it is no guard for itself.
// EXPECT: line=5 rule=optional-unwrap message=forced optional unwrap
// EXPECT: line=10 rule=optional-unwrap message=forced optional unwrap
pub fn compound(a: ?u8, b: ?u8) u8 {
    if (a == null or b == null) return a.?;
    return 0;
}

pub fn simple(a: ?u8) u8 {
    if (a == null) return a.?;
    return 0;
}
