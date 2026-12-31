// The body of a `defer` runs where the block is left.

pub fn afterBlock(p: ?u8, flag: bool) u8 {
    var x = p;
    if (x == null) return 0;
    {
        defer x = null;
        if (flag) return x.?;
    }
    return x.?;
}

// EXPECT: line=10 rule=optional-unwrap
