// A call leaves a guard in place. A write to another field, or an assignment later in the body of a
// `for`, does not touch what is known.
// EXPECT: none
extern fn log() void;
extern fn next() ?u8;

const Parser = struct {
    current: ?u8,
    other: ?u8,
    count: usize,

    pub fn afterFieldWrite(self: *Parser) u8 {
        if (self.current == null and self.other == null) return 0;
        self.count += 1;
        if (self.current) |value| return value;
        return self.other.?;
    }

    pub fn guardAcrossCallAndJoin(self: *Parser, flag: bool) u8 {
        if (self.current == null) return 0;
        if (flag) log();
        self.count += 1;
        return self.current.?;
    }
};

pub fn parameterAcrossCall(p: ?*u8, q: ?u8) u8 {
    if (p == null and q == null) return 0;
    log();
    return if (p == null) q.? else p.?.*;
}

pub fn assignedLaterInFor(items: []const u8, first: ?u8) u8 {
    var x = first;
    if (x == null) return 0;
    var sum: u8 = 0;
    for (items) |item| {
        const value = x.?;
        sum +%= value +% item;
        x = next() orelse return 1;
    }
    return sum;
}
