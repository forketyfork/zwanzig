// The right side of `or` runs only when every null check on its left is false.
// EXPECT: none
pub fn check(a: ?u8, b: ?u8, x: u8) bool {
    return a == null or b == null or a.? + b.? == x;
}
