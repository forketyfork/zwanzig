// EXPECT: line=3 rule=identifier-style end_col=28
fn foo() void {
    _ = bar() catch |BadErr| {};
}

fn bar() !void {}
