// An unwrap in the operand of a binary operator or in a break value is checked too.
// EXPECT: line=7 rule=optional-unwrap message=forced optional unwrap
// EXPECT: line=8 rule=optional-unwrap message=forced optional unwrap
// EXPECT: line=10 rule=optional-unwrap message=forced optional unwrap
pub fn main() void {
    var maybe: ?u8 = null;
    const or_result = maybe.? | 1;
    const sum = 1 + maybe.?;
    const labeled = blk: {
        break :blk maybe.?;
    };
    _ = .{ or_result, sum, labeled };
}
