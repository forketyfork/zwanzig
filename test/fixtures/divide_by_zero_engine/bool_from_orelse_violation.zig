// A bool that `orelse return` assigns is only known not to be null. It can be true and false.
// EXPECT: line=13 rule=divide-by-zero-engine severity=error message=division by zero
// EXPECT: line=16 rule=divide-by-zero-engine severity=error message=division by zero
fn load() ?bool {
    return null;
}

pub fn assigned(d: u8) u8 {
    var flag = false;
    flag = load() orelse return 1;
    const zero: u8 = 0;
    if (flag) {
        return d / zero;
    }
    const other: u8 = 0;
    return d / other;
}
