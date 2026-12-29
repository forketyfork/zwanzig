// Test: shadowing inside the return type and a parameter type of a function
// EXPECT: line=7 col=19 rule=shadowed-variable message=shadows
// EXPECT: line=18 col=19 rule=shadowed-variable message=shadows
fn foo() struct {
    fn get(x: u8) u8 {
        {
            const x = 1;
            _ = x;
        }
        return x;
    }
} {
    return .{};
}
fn bar(arg: struct {
    fn get(y: u8) u8 {
        {
            const y = 1;
            _ = y;
        }
        return y;
    }
}) void {
    _ = arg;
}
