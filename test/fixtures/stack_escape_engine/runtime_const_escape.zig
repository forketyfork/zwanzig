const Pair = struct { a: u8, b: u8 };

fn runtimeElement(n: u8) *const [3]u8 {
    const a: [3]u8 = .{ n, 2, 3 };
    return &a;
}

fn runtimeElementSlice(n: u8) []const u8 {
    const a = [_]u8{ 1, n, 3 };
    return a[0..];
}

fn builtFromParameter(src: [3]u8) *const [3]u8 {
    const a = src;
    return &a;
}

fn runtimeStructField(n: u8) *const Pair {
    const p: Pair = .{ .a = 1, .b = n };
    return &p;
}

fn mutableLocal() *const [3]u8 {
    var a: [3]u8 = .{ 1, 2, 3 };
    return &a;
}

fn nameFromRuntimeConst(n: u8) []const u8 {
    const k = n + 1;
    const a = [_]u8{ k, 2 };
    return a[0..];
}

var shared: Holder = .{ .view = &.{} };

const Holder = struct { view: []const u8 };

const Ref = struct { target: *Holder = &shared };

fn throughDefaultPointer() []const u8 {
    var buf: [4]u8 = undefined;
    const r = Ref{};
    r.target.view = buf[0..];
    return r.target.view[0..];
}

// EXPECT: line=5 rule=stack-escape-engine severity=error message=Stack-backed value escapes via return value
// EXPECT: line=10 rule=stack-escape-engine severity=error message=Stack-backed value escapes via return value
// EXPECT: line=15 rule=stack-escape-engine severity=error message=Stack-backed value escapes via return value
// EXPECT: line=20 rule=stack-escape-engine severity=error message=Stack-backed value escapes via return value
// EXPECT: line=25 rule=stack-escape-engine severity=error message=Stack-backed value escapes via return value
// EXPECT: line=31 rule=stack-escape-engine severity=error message=Stack-backed value escapes via return value
// EXPECT: line=44 rule=stack-escape-engine severity=error message=Stack-backed value escapes via return value
