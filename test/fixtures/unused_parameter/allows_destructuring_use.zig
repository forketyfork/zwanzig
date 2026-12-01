// EXPECT: none
// A parameter read only in the value or a target of a destructuring declaration is used.
const Pair = struct { a: u32, b: u32 };

fn inValue(n: u32) u32 {
    const a, const b = .{ n, n + 1 };
    return a + b;
}

fn inTarget(p: *Pair, n: u32) void {
    p.a, p.b = .{ n, 2 };
}
