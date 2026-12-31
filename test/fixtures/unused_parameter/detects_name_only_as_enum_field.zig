// Test: an enum field of a nested function is not a use of the parameter of the same name
// EXPECT: line=3 rule=unused-parameter end_col=17 message=Unused parameter 'kind'
pub fn make(kind: u8) type {
    return struct {
        pub fn describe() []const u8 {
            const Kind = enum { kind, other };
            return @tagName(Kind.other);
        }
    };
}
