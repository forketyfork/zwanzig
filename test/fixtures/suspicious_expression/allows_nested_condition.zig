// EXPECT: none
fn nested(x: *u32) u32 {
    if (x.* == 1) {
        x.* += 1;
        if (x.* == 1) return 1;
    }
    if (x.* == 1) return 2;
    return 0;
}
