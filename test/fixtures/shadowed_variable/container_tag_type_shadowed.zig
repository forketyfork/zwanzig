// Test: shadowing inside the tag type of a container
// EXPECT: line=7 col=19 rule=shadowed-variable message=shadows
fn foo() void {
    const Tag = enum(blk: {
        const bits = u8;
        {
            const bits = u16;
            _ = bits;
        }
        break :blk bits;
    }) { a };
    _ = Tag;
}
