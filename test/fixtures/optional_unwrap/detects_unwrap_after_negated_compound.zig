// Negating a compound condition flips what each operand has to prove.
// EXPECT: line=6 rule=optional-unwrap message=forced optional unwrap
// EXPECT: line=11 rule=optional-unwrap message=forced optional unwrap
// EXPECT: line=15 rule=optional-unwrap message=forced optional unwrap
pub fn negatedAnd(a: ?u8, flag: bool) bool {
    return !(a == null and flag) and a.? == 1;
}

pub fn doubleNegation(a: ?u8, flag: bool) u8 {
    if (!!(a == null and flag)) return 0;
    return a.?;
}

pub fn elseBranch(a: ?u8, flag: bool) u8 {
    return if (a == null and flag) 0 else a.?;
}
