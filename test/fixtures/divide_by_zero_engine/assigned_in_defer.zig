// The body of a `defer` gives a variable its value where the block is left.

pub fn becomesNonZero(items: []const u32) u32 {
    var divisor: u32 = 0;
    {
        defer divisor = 2;
        if (items.len > 100) return 1;
    }
    return 10 / divisor;
}

pub fn becomesZero(items: []const u32) u32 {
    var divisor: u32 = 2;
    {
        defer divisor = 0;
        if (items.len > 100) return 1;
    }
    return 10 / divisor;
}

pub fn beforeTheEnd(items: []const u32) u32 {
    var divisor: u32 = 2;
    {
        defer divisor = 0;
        if (items.len > 100) return 10 / divisor;
    }
    return 1;
}

pub fn inDeferredCode(items: []const u32) void {
    var divisor: u32 = 1;
    defer _ = 10 / divisor;
    if (items.len > 100) return;
    divisor = 0;
}

pub fn inErrdefer(work: anytype) !void {
    var divisor: u32 = 1;
    divisor = 0;
    errdefer _ = 10 / divisor;
    return work.run();
}

// EXPECT: line=18 rule=divide-by-zero-engine severity=error
// EXPECT: line=32 rule=divide-by-zero-engine
// EXPECT: line=40 rule=divide-by-zero-engine severity=error
