// Test: a declaration in the continue expression of a while shadows the payload
// EXPECT: line=5 col=15 rule=shadowed-variable message=shadows
fn foo(it: anytype) void {
    while (it.next()) |item| : ({
        const item = 0;
        _ = item;
    }) {}
}
