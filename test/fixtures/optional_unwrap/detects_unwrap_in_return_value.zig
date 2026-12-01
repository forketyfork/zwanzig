// An unwrap in a return value belongs to the function, like any other statement.
// EXPECT: line=6 rule=optional-unwrap message=forced optional unwrap
pub fn main() u8 {
    var maybe: ?u8 = null;
    // The null value reaches the return.
    return maybe.?;
}
