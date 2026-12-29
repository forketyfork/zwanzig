// Test: the tag capture of a switch case shadows an outer variable
// EXPECT: line=6 col=32 rule=shadowed-variable message=shadows
fn foo(u: anytype) void {
    const tag = 1;
    switch (u) {
        inline else => |value, tag| {
            _ = value;
            _ = tag;
        },
    }
}
