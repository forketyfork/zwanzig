// EXPECT: line=4 col=11 rule=unused-decl severity=warning message=Declaration 'bar' is never used
// EXPECT: line=6 col=8 rule=unused-decl severity=warning message=Function 'baz' is never used
const foo = struct {
    const bar = struct {};

    fn baz() void {}

    pub const used_pub = 1;
};

pub fn main() void {
    _ = foo;
}
