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
var globals = [_]i8{ 1, 2 };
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

fn globalArrayCapture() *const Pair {
    inline for (globals) |v| {
        return &.{ .a = v, .b = 2 };
    }
    unreachable;
}

fn parameterArrayCapture(arr: [2]i8) *const Pair {
    inline for (arr) |v| {
        return &.{ .a = v, .b = 2 };
    }
    unreachable;
}

fn mixedTupleCapture(n: i8) *const Pair {
    inline for (.{ n, 2 }) |v| {
        return &.{ .a = v, .b = 2 };
    }
    unreachable;
}

fn localArrayCapture() *const Pair {
    var local = [_]i8{ 1, 2 };
    _ = &local;
    inline for (local) |v| {
        return &.{ .a = v, .b = 2 };
    }
    unreachable;
}

fn runtimeLoopCapture(items: []const i8) *const Pair {
    for (items) |v| {
        return &.{ .a = v, .b = 2 };
    }
    unreachable;
}

fn valueOverMutableAddress() *const Pair {
    inline for (&globals) |v| {
        return &.{ .a = v, .b = 2 };
    }
    unreachable;
}

fn loadThroughPointerCapture() *const Pair {
    inline for (&globals) |*v| {
        return &.{ .a = v.*, .b = 2 };
    }
    unreachable;
}


// EXPECT: line=25 rule=stack-escape-engine severity=error message=Stack-backed value escapes via return value
// EXPECT: line=29 rule=stack-escape-engine severity=error message=Stack-backed value escapes via return value
// EXPECT: line=33 rule=stack-escape-engine severity=error message=Stack-backed value escapes via return value
// EXPECT: line=38 rule=stack-escape-engine severity=error message=Stack-backed value escapes via return value
// EXPECT: line=43 rule=stack-escape-engine severity=error message=Stack-backed value escapes via return value
// EXPECT: line=47 rule=stack-escape-engine severity=error message=Stack-backed value escapes via return value
// EXPECT: line=51 rule=stack-escape-engine severity=error message=Stack-backed value escapes via return value
// EXPECT: line=55 rule=stack-escape-engine severity=error message=Stack-backed value escapes via return value
// EXPECT: line=59 rule=stack-escape-engine severity=error message=Stack-backed value escapes via return value
// EXPECT: line=63 rule=stack-escape-engine severity=error message=Stack-backed value escapes via return value
// EXPECT: line=67 rule=stack-escape-engine severity=error message=Stack-backed value escapes via return value
// EXPECT: line=71 rule=stack-escape-engine severity=error message=Stack-backed value escapes via return value
// EXPECT: line=75 rule=stack-escape-engine severity=error message=Stack-backed value escapes via return value
// EXPECT: line=79 rule=stack-escape-engine severity=error message=Stack-backed value escapes via return value
// EXPECT: line=83 rule=stack-escape-engine severity=error message=Stack-backed value escapes via return value
// EXPECT: line=90 rule=stack-escape-engine severity=error message=Stack-backed value escapes via return value
// EXPECT: line=94 rule=stack-escape-engine severity=error message=Stack-backed value escapes via return value
// EXPECT: line=98 rule=stack-escape-engine severity=error message=Stack-backed value escapes via return value
// EXPECT: line=103 rule=stack-escape-engine severity=error message=Stack-backed value escapes via return value
// EXPECT: line=110 rule=stack-escape-engine severity=error message=Stack-backed value escapes via return value
// EXPECT: line=117 rule=stack-escape-engine severity=error message=Stack-backed value escapes via return value
// EXPECT: line=126 rule=stack-escape-engine severity=error message=Stack-backed value escapes via return value
// EXPECT: line=133 rule=stack-escape-engine severity=error message=Stack-backed value escapes via return value
// EXPECT: line=140 rule=stack-escape-engine severity=error message=Stack-backed value escapes via return value
// EXPECT: line=147 rule=stack-escape-engine severity=error message=Stack-backed value escapes via return value
