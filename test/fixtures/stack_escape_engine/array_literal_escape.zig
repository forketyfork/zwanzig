const Pair = struct { a: i8, b: i8 };

var counter: i8 = 0;
var globals = [_]i8{ 1, 2 };
var state: Pair = .{ .a = 1, .b = 2 };
var items = [_]i8{ 1, 2, 3 };

const counter_ptr = &counter;
const state_ptr = &state;
const items_ptr = &items;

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

fn loadThroughAddress() *const [1]i8 {
    return &.{(&counter).*};
}

fn loadThroughGlobalPointer() *const [1]i8 {
    return &.{counter_ptr.*};
}

fn fieldThroughGlobalPointer() *const [1]i8 {
    return &.{state_ptr.a};
}

fn indexThroughGlobalPointer() *const [1]i8 {
    return &.{items_ptr[0]};
}

fn assemblyOutput() *const [1]usize {
    return &.{asm volatile (""
        : [result] "=r" (-> usize),
    )};
}

fn callByBuiltin() *const [1]i8 {
    return &.{@call(.auto, parse, .{1})};
}

fn neverInlinedCall() *const [1]i8 {
    return &.{@call(.never_inline, parse, .{1})};
}

fn valueOverMutableAddress() *const [1]i8 {
    inline for (&globals) |v| {
        return &.{v};
    }
    unreachable;
}


// EXPECT: line=21 rule=stack-escape-engine severity=error message=Stack-backed value escapes via return value
// EXPECT: line=25 rule=stack-escape-engine severity=error message=Stack-backed value escapes via return value
// EXPECT: line=29 rule=stack-escape-engine severity=error message=Stack-backed value escapes via return value
// EXPECT: line=33 rule=stack-escape-engine severity=error message=Stack-backed value escapes via return value
// EXPECT: line=37 rule=stack-escape-engine severity=error message=Stack-backed value escapes via return value
// EXPECT: line=41 rule=stack-escape-engine severity=error message=Stack-backed value escapes via return value
// EXPECT: line=45 rule=stack-escape-engine severity=error message=Stack-backed value escapes via return value
// EXPECT: line=50 rule=stack-escape-engine severity=error message=Stack-backed value escapes via return value
// EXPECT: line=54 rule=stack-escape-engine severity=error message=Stack-backed value escapes via return value
// EXPECT: line=60 rule=stack-escape-engine severity=error message=Stack-backed value escapes via return value
// EXPECT: line=64 rule=stack-escape-engine severity=error message=Stack-backed value escapes via return value
// EXPECT: line=68 rule=stack-escape-engine severity=error message=Stack-backed value escapes via return value
// EXPECT: line=72 rule=stack-escape-engine severity=error message=Stack-backed value escapes via return value
// EXPECT: line=76 rule=stack-escape-engine severity=error message=Stack-backed value escapes via return value
// EXPECT: line=80 rule=stack-escape-engine severity=error message=Stack-backed value escapes via return value
// EXPECT: line=84 rule=stack-escape-engine severity=error message=Stack-backed value escapes via return value
// EXPECT: line=88 rule=stack-escape-engine severity=error message=Stack-backed value escapes via return value
// EXPECT: line=92 rule=stack-escape-engine severity=error message=Stack-backed value escapes via return value
// EXPECT: line=96 rule=stack-escape-engine severity=error message=Stack-backed value escapes via return value
// EXPECT: line=100 rule=stack-escape-engine severity=error message=Stack-backed value escapes via return value
// EXPECT: line=104 rule=stack-escape-engine severity=error message=Stack-backed value escapes via return value
// EXPECT: line=108 rule=stack-escape-engine severity=error message=Stack-backed value escapes via return value
// EXPECT: line=112 rule=stack-escape-engine severity=error message=Stack-backed value escapes via return value
// EXPECT: line=116 rule=stack-escape-engine severity=error message=Stack-backed value escapes via return value
// EXPECT: line=122 rule=stack-escape-engine severity=error message=Stack-backed value escapes via return value
// EXPECT: line=126 rule=stack-escape-engine severity=error message=Stack-backed value escapes via return value
// EXPECT: line=131 rule=stack-escape-engine severity=error message=Stack-backed value escapes via return value
