// The value of a destructuring declaration is part of the function it sits in.
// EXPECT: none
pub fn check() u8 {
    var maybe: ?u8 = null;
    const a, const b = if (maybe != null) .{ maybe.?, 1 } else .{ 0, 0 };
    return a + b;
}
