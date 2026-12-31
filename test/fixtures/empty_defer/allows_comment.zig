// EXPECT: none
// A comment in the block gives the reason (#322).
fn foo() void {
    defer {
        // TODO: cleanup
    }
}
