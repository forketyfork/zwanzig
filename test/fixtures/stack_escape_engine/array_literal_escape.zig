const Pair = struct { a: i8, b: i8 };

var counter: i8 = 0;

fn parse(n: i8) i8 {
    return n + 1;
}

fn mayFail() !i8 {
    return 1;
}

fn runtimeElement(n: i8) *const [2]i8 {
    return &.{ n, 2 };
}

fn explicitType(n: i8) *const [2]i8 {
    return &[_]i8{ n, 2 };
}

fn nestedRuntimeElement(n: i8) *const [2][2]i8 {
    return &.{ .{ n, 2 }, .{ 3, 4 } };
}

fn deeplyNestedRuntimeElement(n: i8) *const [2][2]i8 {
    return &.{ .{ 1, 2 }, .{ 3, n } };
}

fn structElement(n: i8) *const [2]Pair {
    return &.{ .{ .a = n, .b = 2 }, .{ .a = 3, .b = 4 } };
}

fn negatedRuntime(n: i8) *const [2]i8 {
    return &.{ -n, 2 };
}

fn arithmeticOnRuntime(n: i8) *const [2]i8 {
    return &.{ n + 1, 2 };
}

fn runtimeConst(n: i8) *const [2]i8 {
    const k = n + 1;
    return &.{ k, 2 };
}

fn globalVarRead() *const [2]i8 {
    return &.{ counter, 2 };
}

fn addressOfLocal() *const [1]*const i8 {
    var local: i8 = 1;
    _ = &local;
    return &.{&local};
}

fn indexedParameter(arr: [2]i8) *const [2]i8 {
    return &.{ arr[0], 2 };
}

fn fieldOfParameter(p: Pair) *const [2]i8 {
    return &.{ p.a, 2 };
}

fn lengthOfSlice(s: []const u8) *const [1]usize {
    return &.{s.len};
}

fn runtimeBranch(flag: bool) *const [1]i8 {
    return &.{if (flag) 1 else 2};
}

fn callResult() *const [2]i8 {
    return &.{ parse(1), 2 };
}

fn tryResult() !*const [1]i8 {
    return &.{try mayFail()};
}

fn catchResult() *const [1]i8 {
    return &.{mayFail() catch 0};
}

fn atomicRead() *const [1]i8 {
    return &.{@atomicLoad(i8, &counter, .seq_cst)};
}

fn addressAsInteger() *const [1]usize {
    return &.{@intFromPtr(&counter)};
}
// EXPECT: line=14 rule=stack-escape-engine severity=error message=Stack-backed value escapes via return value
// EXPECT: line=18 rule=stack-escape-engine severity=error message=Stack-backed value escapes via return value
// EXPECT: line=22 rule=stack-escape-engine severity=error message=Stack-backed value escapes via return value
// EXPECT: line=26 rule=stack-escape-engine severity=error message=Stack-backed value escapes via return value
// EXPECT: line=30 rule=stack-escape-engine severity=error message=Stack-backed value escapes via return value
// EXPECT: line=34 rule=stack-escape-engine severity=error message=Stack-backed value escapes via return value
// EXPECT: line=38 rule=stack-escape-engine severity=error message=Stack-backed value escapes via return value
// EXPECT: line=43 rule=stack-escape-engine severity=error message=Stack-backed value escapes via return value
// EXPECT: line=47 rule=stack-escape-engine severity=error message=Stack-backed value escapes via return value
// EXPECT: line=53 rule=stack-escape-engine severity=error message=Stack-backed value escapes via return value
// EXPECT: line=57 rule=stack-escape-engine severity=error message=Stack-backed value escapes via return value
// EXPECT: line=61 rule=stack-escape-engine severity=error message=Stack-backed value escapes via return value
// EXPECT: line=65 rule=stack-escape-engine severity=error message=Stack-backed value escapes via return value
// EXPECT: line=69 rule=stack-escape-engine severity=error message=Stack-backed value escapes via return value
// EXPECT: line=73 rule=stack-escape-engine severity=error message=Stack-backed value escapes via return value
// EXPECT: line=77 rule=stack-escape-engine severity=error message=Stack-backed value escapes via return value
// EXPECT: line=81 rule=stack-escape-engine severity=error message=Stack-backed value escapes via return value
// EXPECT: line=85 rule=stack-escape-engine severity=error message=Stack-backed value escapes via return value
// EXPECT: line=89 rule=stack-escape-engine severity=error message=Stack-backed value escapes via return value
