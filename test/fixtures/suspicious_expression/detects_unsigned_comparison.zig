const std = @import("std");
const Scroll = struct { top: u32 };
const Index = usize;

fn countDown(s: []const u8) u32 {
    var n: u32 = 0;
    var i: usize = s.len - 1;
    while (i >= 0) : (i -= 1) n += s[i];
    return n;
}

fn field(scroll: *Scroll) void {
    while (scroll.top >= 0) : (scroll.top -= 1) {}
}

fn mirrored(i: Index) bool {
    return 0 <= i;
}

fn negative(s: []const u8, i: Index) bool {
    return s.len < 0 or 0 > i;
}

fn asserted(i: Index) void {
    std.debug.assert(i < 0);
}

// EXPECT: line=8 col=12 end_col=18 rule=suspicious-expression severity=warning message=always true
// EXPECT: line=13 rule=suspicious-expression severity=warning message=always true
// EXPECT: line=17 rule=suspicious-expression severity=warning message=always true
// EXPECT: line=21 rule=suspicious-expression severity=warning message=always false
// EXPECT: line=21 rule=suspicious-expression severity=warning message=always false
// EXPECT: line=25 rule=suspicious-expression severity=warning message=always false
