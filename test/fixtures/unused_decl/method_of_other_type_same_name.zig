// EXPECT: line=8 rule=unused-decl severity=warning message=Function 'advance' is never used
value: u32 = 0,

const Other = struct {
    pub fn advance(_: Other) void {}
};

fn advance() void {}

pub fn run(other: Other) void {
    other.advance();
}
