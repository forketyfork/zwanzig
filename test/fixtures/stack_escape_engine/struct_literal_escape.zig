const Pair = struct { a: i8, b: i8 };
const Wrap = struct { p: *const Pair };

fn parse(n: i8) i8 {
    return n + 1;
}

const Alias = parse;

fn Compute(n: i8) i8 {
    return n * 2;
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

fn localAliasOfRuntimeFunction() *const Pair {
    const Local = parse;
    return &.{ .a = Local(1), .b = 2 };
}

fn globalAliasOfRuntimeFunction() *const Pair {
    return &.{ .a = Alias(1), .b = 2 };
}

fn titleCaseRuntimeFunction() *const Pair {
    return &.{ .a = Compute(1), .b = 2 };
}


// EXPECT: line=24 rule=stack-escape-engine severity=error message=Stack-backed value escapes via return value
// EXPECT: line=28 rule=stack-escape-engine severity=error message=Stack-backed value escapes via return value
// EXPECT: line=32 rule=stack-escape-engine severity=error message=Stack-backed value escapes via return value
// EXPECT: line=37 rule=stack-escape-engine severity=error message=Stack-backed value escapes via return value
// EXPECT: line=42 rule=stack-escape-engine severity=error message=Stack-backed value escapes via return value
// EXPECT: line=46 rule=stack-escape-engine severity=error message=Stack-backed value escapes via return value
// EXPECT: line=50 rule=stack-escape-engine severity=error message=Stack-backed value escapes via return value
// EXPECT: line=54 rule=stack-escape-engine severity=error message=Stack-backed value escapes via return value
// EXPECT: line=58 rule=stack-escape-engine severity=error message=Stack-backed value escapes via return value
// EXPECT: line=62 rule=stack-escape-engine severity=error message=Stack-backed value escapes via return value
// EXPECT: line=66 rule=stack-escape-engine severity=error message=Stack-backed value escapes via return value
// EXPECT: line=70 rule=stack-escape-engine severity=error message=Stack-backed value escapes via return value
// EXPECT: line=74 rule=stack-escape-engine severity=error message=Stack-backed value escapes via return value
// EXPECT: line=78 rule=stack-escape-engine severity=error message=Stack-backed value escapes via return value
// EXPECT: line=82 rule=stack-escape-engine severity=error message=Stack-backed value escapes via return value
// EXPECT: line=89 rule=stack-escape-engine severity=error message=Stack-backed value escapes via return value
// EXPECT: line=93 rule=stack-escape-engine severity=error message=Stack-backed value escapes via return value
// EXPECT: line=97 rule=stack-escape-engine severity=error message=Stack-backed value escapes via return value
