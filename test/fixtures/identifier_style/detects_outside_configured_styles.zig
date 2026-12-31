// EXPECT: line=5 rule=identifier-style message=constant 'maxSize' should use snake_case or SCREAMING_SNAKE_CASE naming
// EXPECT: line=6 rule=identifier-style message=function 'readBlock' should use snake_case naming
// EXPECT: line=9 rule=identifier-style message=variable 'RunCount' should use snake_case naming
// CONFIG: {"rules": {"identifier-style": {"constants": ["snake_case", "SCREAMING_SNAKE_CASE"], "functions": ["snake_case"]}}}
pub const maxSize = 16;
pub fn readBlock() void {}

pub fn run() void {
    var RunCount: u32 = 0;
    _ = &RunCount;
}
