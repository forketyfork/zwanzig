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

fn Tag(x: u8) type {
    return enum(@TypeOf(x - x)) { a, b };
}

fn aligned(y: u32) void {
    var v: u32 align(@alignOf(@TypeOf(y ^ y))) = 0;
    _ = &v;
}
