// A call or an assignment between two operands can change what the first one checked, so the two
// checks do not contradict each other.
// EXPECT: line=20 rule=divide-by-zero-engine severity=error message=division by zero
// EXPECT: line=28 rule=divide-by-zero-engine severity=error message=division by zero
// EXPECT: line=35 rule=divide-by-zero-engine severity=error message=division by zero
// EXPECT: line=41 rule=divide-by-zero-engine severity=error message=division by zero
// EXPECT: line=52 rule=divide-by-zero-engine severity=error message=division by zero
const std = @import("std");

const Reader = struct {
    cur: ?u8 = null,
    fn load(self: *Reader) bool {
        self.cur = 1;
        return true;
    }

    pub fn inIf(self: *Reader, d: u8) u8 {
        if (self.cur == null and self.load() and self.cur != null) {
            const zero: u8 = 0;
            return d / zero;
        }
        return 0;
    }

    pub fn inWhile(self: *Reader, q: ?u8, d: u8) u8 {
        while (self.cur == null and self.load() and self.cur != null) {
            const zero: u8 = 0;
            if (q == null) return d / zero;
        }
        return 0;
    }
    pub fn inAssertion(self: *Reader, q: ?u8, d: u8) u8 {
        std.debug.assert(self.cur == null and self.load() and self.cur != null);
        const zero: u8 = 0;
        if (q == null) return d / zero;
        return 0;
    }
    pub fn afterFalseOr(self: *Reader, d: u8) u8 {
        if (self.cur != null or !self.load() or self.cur == null) return 0;
        const zero: u8 = 0;
        return d / zero;
    }
};

pub fn assignment(p: ?u8, d: u8) u8 {
    var x = p;
    if (x == null and blk: {
        x = 1;
        break :blk true;
    } and x != null) {
        const zero: u8 = 0;
        return d / zero;
    }
    return 0;
}
