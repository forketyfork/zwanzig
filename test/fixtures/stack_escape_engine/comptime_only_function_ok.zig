// EXPECT: none
// A `const` of a function that only the compiler runs is static memory.
const squares: []const u8 = makeSquares();

fn makeSquares() []const u8 {
    var buf: [8]u8 = undefined;
    for (&buf, 0..) |*b, i| b.* = i * i;
    const final = buf;
    return &final;
}

fn makeSlice() []const u8 {
    var buf: [8]u8 = undefined;
    buf[0] = 1;
    const final = buf;
    return final[0..4];
}

fn useInBlock() usize {
    const bytes = comptime makeSlice();
    return bytes.len;
}

fn helper(n: usize) []const u8 {
    var buf: [8]u8 = undefined;
    buf[0] = n;
    const final = buf;
    return if (n == 0) &final else helper(n - 1);
}

fn caller() []const u8 {
    return helper(3);
}

const from_caller = caller();

const Table = struct {
    names: []const u8 = make(),

    fn make() []const u8 {
        var buf: [2]u8 = undefined;
        buf[0] = 1;
        const final = buf;
        return &final;
    }
};

fn lengths() []const u8 {
    var buf: [2]u8 = undefined;
    buf[0] = 1;
    const final = buf;
    return &final;
}

fn buffer() void {
    var storage: [lengths().len]u8 = undefined;
    _ = &storage;
    comptime var more: []const u8 = lengths();
    more = more[1..];
}
