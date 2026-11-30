const Wrapper = struct {
    data: [4]u8,
    len: usize,
};

fn splatInit(n: u8) [4]u8 {
    var buf: [4]u8 = @splat(0);
    buf[0] = n;
    return buf;
}

fn undefinedInit(n: u8) [4]u8 {
    var buf: [4]u8 = undefined;
    @memset(&buf, 0);
    buf[0] = n;
    return buf;
}

fn untypedInit(n: u8) [4]u8 {
    var buf = [_]u8{ 0, 0, 0, 0 };
    buf[0] = n;
    return buf;
}

fn viaLocalCopy(n: u8) [4]u8 {
    var buf: [4]u8 = @splat(n);
    const copy = buf;
    buf[0] = 0;
    return copy;
}

fn nestedArray(n: u8) [2][4]u8 {
    var grid: [2][4]u8 = undefined;
    for (&grid) |*row| row.* = @splat(n);
    return grid;
}

fn nestedRow(n: u8) [4]u8 {
    var grid: [2][4]u8 = undefined;
    for (&grid) |*row| row.* = @splat(n);
    return grid[1];
}

fn elementByValue(n: u8) u8 {
    var buf: [4]u8 = @splat(n);
    return buf[2];
}

fn structHoldingArray(n: u8) Wrapper {
    var buf: [4]u8 = @splat(n);
    return .{ .data = buf, .len = 4 };
}

fn structHoldingArrayViaLocal(n: u8) Wrapper {
    var w = Wrapper{ .data = @splat(n), .len = 4 };
    w.len = 2;
    return w;
}

fn fieldArrayByValue(n: u8) [4]u8 {
    const w = Wrapper{ .data = @splat(n), .len = 4 };
    return w.data;
}

fn optionalArray(n: u8) ?[4]u8 {
    var buf: [4]u8 = @splat(n);
    return buf;
}

fn errorUnionArray(n: u8) error{Empty}![4]u8 {
    if (n == 0) return error.Empty;
    var buf: [4]u8 = @splat(n);
    return buf;
}

// EXPECT: none
