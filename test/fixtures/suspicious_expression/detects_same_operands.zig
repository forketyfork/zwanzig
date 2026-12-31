const P = struct { x: u32, flags: u8 };

fn lengths(a: []const u8, b: []const u8) bool {
    return a.len == a.len and a[0] == b[0];
}

fn ints(p: P, i: u32) bool {
    if (p.x != p.x) return false;
    if (i < i) return true;
    return (p.x) - p.x == 0;
}

fn bits(p: P) u8 {
    return p.flags ^ p.flags;
}

fn pointers(p: *const u32) bool {
    return p == p;
}

fn chain(a: bool, b: bool, p: P) bool {
    if (a and b and a) return true;
    return a or (b or p.x == 1) or
        p.x == 1;
}

fn flags(a: u8, b: u8) u8 {
    return a | b | a;
}

const Id = u32;
fn alias(id: Id) u32 {
    return id / id;
}

// EXPECT: line=4 col=12 end_col=26 rule=suspicious-expression severity=warning message=both operands of '=='
// EXPECT: line=8 rule=suspicious-expression severity=warning message=both operands of '!='
// EXPECT: line=9 rule=suspicious-expression severity=warning message=both operands of '<'
// EXPECT: line=10 rule=suspicious-expression severity=warning message=both operands of '-'
// EXPECT: line=14 rule=suspicious-expression severity=warning message=both operands of '^'
// EXPECT: line=18 rule=suspicious-expression severity=warning message=both operands of '=='
// EXPECT: line=22 rule=suspicious-expression severity=warning message=repeats an earlier operand
// EXPECT: line=24 rule=suspicious-expression severity=warning message=repeats an earlier operand
// EXPECT: line=28 rule=suspicious-expression severity=warning message=repeats an earlier operand
// EXPECT: line=33 rule=suspicious-expression severity=warning message=both operands of '/'
