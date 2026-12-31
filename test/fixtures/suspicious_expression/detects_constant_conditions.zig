const E = enum { a, b, c };

fn notBoth(c: u8) bool {
    return c != ' ' or c != '\t';
}

fn mirrored(x: u32) bool {
    return 1 != x or x != 2;
}

fn both(e: E) bool {
    return e == .a and e == .b;
}

fn inChain(x: u32, ready: bool) bool {
    return ready or x != 0x10 or (x != 17);
}

fn errors(err: anyerror) bool {
    return err != error.A or err != error.B;
}

fn negative(x: i32) bool {
    return x != -1 or x != 1;
}

// EXPECT: line=24 rule=suspicious-expression severity=warning message=always true
// EXPECT: line=4 col=12 end_col=33 rule=suspicious-expression severity=warning message=always true
// EXPECT: line=8 rule=suspicious-expression severity=warning message=always true
// EXPECT: line=12 rule=suspicious-expression severity=warning message=always false
// EXPECT: line=16 rule=suspicious-expression severity=warning message=always true
// EXPECT: line=20 rule=suspicious-expression severity=warning message=always true
