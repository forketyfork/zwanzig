// EXPECT: line=3 rule=empty-errdefer end_col=13
fn foo() !void {
    errdefer {}
    return;
}
