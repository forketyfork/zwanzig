// EXPECT: line=6 rule=unreachable-code-engine end_line=8 end_col=6
fn foo() i32 {
    const enabled = (1 + 1) == 2;
    if (enabled) {
        return 1;
    } else {
        return 0;
    }
}
