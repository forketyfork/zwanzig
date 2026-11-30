const Pair = struct { a: i8, b: i8 };
const Wrap = struct { p: *const Pair };

fn parse(n: i8) i8 {
    return n + 1;
}

fn mayFail() !i8 {
    return 1;
}

var counter: i8 = 0;
var state: Pair = .{ .a = 1, .b = 2 };

const state_ptr = &state;

fn runtimeField(n: i8) *const Pair {
    return &Pair{ .a = n, .b = 2 };
}

fn anonymousRuntimeField(n: i8) *const Pair {
    return &.{ .a = n, .b = 2 };
}

fn nestedRuntimeField(n: i8) *const Wrap {
    return &Wrap{ .p = &Pair{ .a = n, .b = 1 } };
}

fn addressOfLocal() *const Wrap {
    var local = Pair{ .a = 1, .b = 2 };
    return &Wrap{ .p = &local };
}

fn fieldFromRuntimeConst(n: i8) *const Pair {
    const k = n + 1;
    return &.{ .a = k, .b = 2 };
}

fn globalVarRead() *const Pair {
    return &.{ .a = counter, .b = 2 };
}

fn loadThroughAddress() *const Pair {
    return &.{ .a = (&counter).*, .b = 2 };
}

fn fieldThroughGlobalPointer() *const Pair {
    return &.{ .a = state_ptr.a, .b = 2 };
}

fn callResult() *const Pair {
    return &.{ .a = parse(1), .b = 2 };
}

fn tryResult() !*const Pair {
    return &.{ .a = try mayFail(), .b = 2 };
}

fn catchResult() *const Pair {
    return &.{ .a = mayFail() catch 0, .b = 2 };
}

fn nestedCallResult() *const Wrap {
    return &Wrap{ .p = &Pair{ .a = parse(1), .b = 2 } };
}

fn callByBuiltin() *const Pair {
    return &.{ .a = @call(.auto, parse, .{1}), .b = 2 };
}

fn atomicRead() *const Pair {
    return &.{ .a = @atomicLoad(i8, &counter, .seq_cst), .b = 2 };
}

fn assemblyOutput() *const struct { r: usize } {
    return &.{ .r = asm volatile (""
        : [result] "=r" (-> usize),
    ) };
}


// EXPECT: line=18 rule=stack-escape-engine severity=error message=Stack-backed value escapes via return value
// EXPECT: line=22 rule=stack-escape-engine severity=error message=Stack-backed value escapes via return value
// EXPECT: line=26 rule=stack-escape-engine severity=error message=Stack-backed value escapes via return value
// EXPECT: line=31 rule=stack-escape-engine severity=error message=Stack-backed value escapes via return value
// EXPECT: line=36 rule=stack-escape-engine severity=error message=Stack-backed value escapes via return value
// EXPECT: line=40 rule=stack-escape-engine severity=error message=Stack-backed value escapes via return value
// EXPECT: line=44 rule=stack-escape-engine severity=error message=Stack-backed value escapes via return value
// EXPECT: line=48 rule=stack-escape-engine severity=error message=Stack-backed value escapes via return value
// EXPECT: line=52 rule=stack-escape-engine severity=error message=Stack-backed value escapes via return value
// EXPECT: line=56 rule=stack-escape-engine severity=error message=Stack-backed value escapes via return value
// EXPECT: line=60 rule=stack-escape-engine severity=error message=Stack-backed value escapes via return value
// EXPECT: line=64 rule=stack-escape-engine severity=error message=Stack-backed value escapes via return value
// EXPECT: line=68 rule=stack-escape-engine severity=error message=Stack-backed value escapes via return value
// EXPECT: line=72 rule=stack-escape-engine severity=error message=Stack-backed value escapes via return value
// EXPECT: line=76 rule=stack-escape-engine severity=error message=Stack-backed value escapes via return value
