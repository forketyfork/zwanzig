// EXPECT: none
// An empty list turns the check of a kind off.
// CONFIG: {"rules": {"identifier-style": {"constants": [], "functions": []}}}
pub const Mixed_Name = 1;
pub fn Mixed_Function() void {}
