// Test: `@"value"` and `value` are the same name
// EXPECT: line=6 col=15 rule=shadowed-variable message=shadows
fn foo() void {
    const @"value" = 1;
    {
        const value = 2;
        _ = value;
    }
    _ = @"value";
}
