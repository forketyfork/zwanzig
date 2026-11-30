const Pair = struct { a: i8, b: i8 };

var counter: i8 = 0;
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

// EXPECT: line=20 rule=stack-escape-engine severity=error message=Stack-backed value escapes via return value
// EXPECT: line=24 rule=stack-escape-engine severity=error message=Stack-backed value escapes via return value
// EXPECT: line=28 rule=stack-escape-engine severity=error message=Stack-backed value escapes via return value
// EXPECT: line=32 rule=stack-escape-engine severity=error message=Stack-backed value escapes via return value
// EXPECT: line=36 rule=stack-escape-engine severity=error message=Stack-backed value escapes via return value
// EXPECT: line=40 rule=stack-escape-engine severity=error message=Stack-backed value escapes via return value
// EXPECT: line=44 rule=stack-escape-engine severity=error message=Stack-backed value escapes via return value
// EXPECT: line=49 rule=stack-escape-engine severity=error message=Stack-backed value escapes via return value
// EXPECT: line=53 rule=stack-escape-engine severity=error message=Stack-backed value escapes via return value
// EXPECT: line=59 rule=stack-escape-engine severity=error message=Stack-backed value escapes via return value
// EXPECT: line=63 rule=stack-escape-engine severity=error message=Stack-backed value escapes via return value
// EXPECT: line=67 rule=stack-escape-engine severity=error message=Stack-backed value escapes via return value
// EXPECT: line=71 rule=stack-escape-engine severity=error message=Stack-backed value escapes via return value
// EXPECT: line=75 rule=stack-escape-engine severity=error message=Stack-backed value escapes via return value
// EXPECT: line=79 rule=stack-escape-engine severity=error message=Stack-backed value escapes via return value
// EXPECT: line=83 rule=stack-escape-engine severity=error message=Stack-backed value escapes via return value
// EXPECT: line=87 rule=stack-escape-engine severity=error message=Stack-backed value escapes via return value
// EXPECT: line=91 rule=stack-escape-engine severity=error message=Stack-backed value escapes via return value
// EXPECT: line=95 rule=stack-escape-engine severity=error message=Stack-backed value escapes via return value
// EXPECT: line=99 rule=stack-escape-engine severity=error message=Stack-backed value escapes via return value
// EXPECT: line=103 rule=stack-escape-engine severity=error message=Stack-backed value escapes via return value
// EXPECT: line=107 rule=stack-escape-engine severity=error message=Stack-backed value escapes via return value
// EXPECT: line=111 rule=stack-escape-engine severity=error message=Stack-backed value escapes via return value
// EXPECT: line=115 rule=stack-escape-engine severity=error message=Stack-backed value escapes via return value
// EXPECT: line=121 rule=stack-escape-engine severity=error message=Stack-backed value escapes via return value
// EXPECT: line=125 rule=stack-escape-engine severity=error message=Stack-backed value escapes via return value
