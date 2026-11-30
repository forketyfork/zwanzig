// EXPECT: none
const Pair = struct { a: u8, b: u8 };

fn arrayAddress() *const [3]u8 {
    const a: [3]u8 = .{ 1, 2, 3 };
    return &a;
}

fn arraySlice() []const u8 {
    const a = [_]u8{ 1, 2, 3 };
    return a[0..];
}

fn arraySliceViaLocal() []const u8 {
    const a = [_]u8{ 4, 5, 6 };
    const view = a[1..];
    return view;
}

fn elementAddress() *const u8 {
    const a = [_]u8{ 1, 2, 3 };
    return &a[1];
}

fn structAddress() *const Pair {
    const p: Pair = .{ .a = 1, .b = 2 };
    return &p;
}

fn fieldAddress() *const u8 {
    const p = Pair{ .a = 1, .b = 2 };
    return &p.b;
}

fn nestedLiterals() []const i16 {
    const a = [_]i16{ @as(i16, 1), -1, 'c' };
    return a[0..];
}

fn splatArray() []const u8 {
    const a: [4]u8 = @splat(0);
    return a[0..];
}

fn castLiteral() *const [2]u8 {
    const a = @as([2]u8, .{ 7, 8 });
    return &a;
}

fn scalarAddress() *const u32 {
    const x: u32 = 5;
    return &x;
}

fn stringElements() []const []const u8 {
    const names = [_][]const u8{ "a", "b" };
    return names[0..];
}
