// EXPECT: none
fn Difference(comptime T: type, x: T) type {
    return @TypeOf(x - x);
}

fn sub(a: u32) @TypeOf(a - a) {
    return a;
}

fn literals() bool {
    return 1 == 1 and 8 - 8 == 0;
}
