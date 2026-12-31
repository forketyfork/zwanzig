// EXPECT: none
fn foo() !void {
    errdefer |err| {
        _ = err;
    }
    return error.Bad;
}
// SKIP_FRONTEND: zig_0_17
