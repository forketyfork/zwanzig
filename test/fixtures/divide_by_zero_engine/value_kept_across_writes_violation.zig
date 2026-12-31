// A write to a named place changes no other place, and the header of a `for` runs before its body.
// EXPECT: line=16 rule=divide-by-zero-engine severity=error message=division by zero
// EXPECT: line=25 rule=divide-by-zero-engine severity=warning message=possible division by zero
// EXPECT: line=35 rule=divide-by-zero-engine severity=error message=division by zero
var first: u8 = 0;
var second: u8 = 0;

const Box = struct {
    n: u8 = 0,
    fn peek(self: @This()) u8 {
        return self.n;
    }
};
pub fn otherGlobal() u8 {
    first = 0;
    second = 5; return 10 / first;
}

/// The first pass of the loop divides by zero.
pub fn assignedInForBody(items: []const u8) u8 {
    var total: u8 = 0;
    var divisor: u8 = 0;
    for (items) |item| {
        total +%= item;
        total +%= 10 / divisor;
        divisor = item;
    }
    return total;
}

pub fn receiverByValue(other: *u8) u8 {
    var box: Box = .{};
    box.n = box.peek();
    var divisor: u8 = 1;
    divisor = 0; other.* = 1; return 10 / divisor;
}
