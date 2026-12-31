const P = struct { x: u32, y: u32, buf: [4]u8 };

fn set(p: *P, x: u32, i: usize) void {
    p.x = x;
    p.y = p.y;
    p.buf[i] = p.buf[i];
    p.* = p.*;
}

fn local() u32 {
    var n: u32 = 1;
    n = n;
    return n;
}

// EXPECT: line=5 col=5 end_col=14 rule=suspicious-expression severity=warning message=itself
// EXPECT: line=6 rule=suspicious-expression severity=warning message=itself
// EXPECT: line=7 rule=suspicious-expression severity=warning message=itself
// EXPECT: line=12 rule=suspicious-expression severity=warning message=itself
