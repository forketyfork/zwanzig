// EXPECT: line=2 rule=unused-decl severity=warning message=Constant 'none' is never used
const none = 1;

pub const Choice = union(enum) { none, some: u8 };
