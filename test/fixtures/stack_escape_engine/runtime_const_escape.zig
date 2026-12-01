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

var counter: u32 = 5;

fn makeArr(n: u8) [3]u8 {
    return .{ n, n, n };
}

fn copyOfGlobalVar() *const u32 {
    const x = counter;
    return &x;
}

fn runtimeCall() *const [3]u8 {
    const x = makeArr(4);
    return &x;
}

fn ifOnRuntimeFlag(flag: bool) *const u32 {
    const x: u32 = if (flag) 1 else 2;
    return &x;
}

fn labeledBlockReadingVar() *const u32 {
    const x = blk: {
        var y: u32 = 5;
        y += 1;
        break :blk y;
    };
    return &x;
}

fn chainFromRuntimeParameter(n: u32) *const u32 {
    const a = n * 2;
    const b = a + 1;
    return &b;
}

fn comptimeMixedWithRuntime(comptime k: u32, n: u32) *const u32 {
    const x = k + n;
    return &x;
}

var pair: Pair = .{ .a = 1, .b = 2 };
var table: [3]u8 = .{ 1, 2, 3 };

fn derefThroughLocalAlias() *const u32 {
    const p = &counter;
    const x = p.*;
    return &x;
}

fn fieldThroughLocalAlias() *const u8 {
    const p = &pair;
    const x = p.a;
    return &x;
}

fn elementThroughLocalAlias() *const u8 {
    const p = &table;
    const x = p[0];
    return &x;
}

fn elementThroughLocalSlice() *const u8 {
    const s = table[0..];
    const x = s[1];
    return &x;
}

fn derefThroughLocalCast() *const u32 {
    const p: *const u32 = @ptrCast(&counter);
    const x = p.*;
    return &x;
}

// EXPECT: line=5 rule=stack-escape-engine severity=error message=Stack-backed value escapes via return value
// EXPECT: line=10 rule=stack-escape-engine severity=error message=Stack-backed value escapes via return value
// EXPECT: line=15 rule=stack-escape-engine severity=error message=Stack-backed value escapes via return value
// EXPECT: line=20 rule=stack-escape-engine severity=error message=Stack-backed value escapes via return value
// EXPECT: line=25 rule=stack-escape-engine severity=error message=Stack-backed value escapes via return value
// EXPECT: line=31 rule=stack-escape-engine severity=error message=Stack-backed value escapes via return value
// EXPECT: line=44 rule=stack-escape-engine severity=error message=Stack-backed value escapes via return value
// EXPECT: line=55 rule=stack-escape-engine severity=error message=Stack-backed value escapes via return value
// EXPECT: line=60 rule=stack-escape-engine severity=error message=Stack-backed value escapes via return value
// EXPECT: line=65 rule=stack-escape-engine severity=error message=Stack-backed value escapes via return value
// EXPECT: line=74 rule=stack-escape-engine severity=error message=Stack-backed value escapes via return value
// EXPECT: line=80 rule=stack-escape-engine severity=error message=Stack-backed value escapes via return value
// EXPECT: line=85 rule=stack-escape-engine severity=error message=Stack-backed value escapes via return value
// EXPECT: line=94 rule=stack-escape-engine severity=error message=Stack-backed value escapes via return value
// EXPECT: line=100 rule=stack-escape-engine severity=error message=Stack-backed value escapes via return value
// EXPECT: line=106 rule=stack-escape-engine severity=error message=Stack-backed value escapes via return value
// EXPECT: line=112 rule=stack-escape-engine severity=error message=Stack-backed value escapes via return value
// EXPECT: line=118 rule=stack-escape-engine severity=error message=Stack-backed value escapes via return value
