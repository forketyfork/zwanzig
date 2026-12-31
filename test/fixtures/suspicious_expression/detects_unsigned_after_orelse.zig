fn literal(a: ?u32) bool {
    return (a orelse 0) >= 0;
}

fn leaves(a: ?u32) bool {
    return (a orelse return false) < 0;
}

fn sameType(a: ?u32, b: u32) bool {
    return (a orelse b) >= 0;
}

// EXPECT: line=2 rule=suspicious-expression severity=warning message=always true
// EXPECT: line=6 rule=suspicious-expression severity=warning message=always false
// EXPECT: line=10 rule=suspicious-expression severity=warning message=always true
