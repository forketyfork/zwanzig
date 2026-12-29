// Test: shadowing inside the type annotation of a variable
// EXPECT: line=7 col=23 rule=shadowed-variable message=shadows
fn foo() void {
    const value: struct {
        fn get(x: u8) u8 {
            {
                const x = 1;
                _ = x;
            }
            return x;
        }
    } = .{};
    _ = value;
}
