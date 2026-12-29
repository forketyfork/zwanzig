// EXPECT: line=4 col=35 rule=unknown-suppression severity=warning message='empty-catch-engine'
// EXPECT: line=4 col=48 rule=unknown-suppression severity=warning message='todos'
pub fn f() void {
    // zwanzig-disable-next-line: empty-catch, todos, unused-decl
    g() catch {};
}

fn g() !void {}
