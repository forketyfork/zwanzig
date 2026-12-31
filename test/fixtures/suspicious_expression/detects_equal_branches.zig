fn expression(c: bool, a: u32, b: u32) u32 {
    return if (c) a + b else a + b;
}

fn statement(c: bool, n: *u32) void {
    if (c) {
        n.* += 1;
    } else {
        n.* += 1;
    }
}

fn withCall(c: bool) void {
    if (c) work() else work();
}

fn work() void {}

// EXPECT: line=2 col=16 end_col=17 rule=suspicious-expression severity=warning message=both branches
// EXPECT: line=6 rule=suspicious-expression severity=warning message=both branches
// EXPECT: line=14 rule=suspicious-expression severity=warning message=both branches

fn commentOnTheNextStatement(c: bool, n: *u32) void {
    if (c) {
        n.* += 1;
    } else {
        n.* += 1;
    }

    // This is about the next statement.
    n.* += 2;
}

// EXPECT: line=24 rule=suspicious-expression severity=warning message=both branches
