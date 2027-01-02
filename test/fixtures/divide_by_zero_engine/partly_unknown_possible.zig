// EXPECT: line=7 rule=divide-by-zero-engine severity=warning confidence=possible message=possible
// EXPECT: line=13 rule=divide-by-zero-engine severity=warning confidence=possible message=possible
// The value is zero on one path and not known on the other.

pub fn testedAndThenUsed(x: u32, log: *u32) u32 {
    if (x == 0) log.* += 1;
    return 10 / x;
}

pub fn unknownOnTheOtherPath(c: bool, n: u32) u32 {
    var d: u32 = n;
    if (c) d = 0;
    return 100 / d;
}
