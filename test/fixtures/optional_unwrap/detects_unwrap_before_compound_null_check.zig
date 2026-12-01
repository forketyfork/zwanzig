// Only the right operand of `and` and `or` runs after the left operand; the left one runs first.
// EXPECT: line=5 rule=optional-unwrap message=forced optional unwrap
// EXPECT: line=9 rule=optional-unwrap message=forced optional unwrap
pub fn andOperand(a: ?u8, flag: bool) bool {
    return a.? == 1 and a != null and flag;
}

pub fn orOperand(a: ?u8, flag: bool) bool {
    return a.? == 1 or a == null or flag;
}
