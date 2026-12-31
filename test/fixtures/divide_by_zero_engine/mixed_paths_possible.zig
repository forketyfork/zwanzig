// EXPECT: rule=divide-by-zero-engine severity=warning confidence=possible message=possible
// Widening merges the two values at the join to an unknown one.
// CONFIG: {"use_widening": false}

pub fn warn(flag: bool) i32 {
    var d: i32 = 2;
    if (flag) {
        d = 0;
    }
    return @divTrunc(20, d);
}
