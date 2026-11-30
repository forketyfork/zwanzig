const Pair = struct { a: i8, b: i8 };
const Wrap = struct { p: *const Pair };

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

// EXPECT: line=10 rule=stack-escape-engine severity=error message=Stack-backed value escapes via return value
// EXPECT: line=14 rule=stack-escape-engine severity=error message=Stack-backed value escapes via return value
// EXPECT: line=18 rule=stack-escape-engine severity=error message=Stack-backed value escapes via return value
// EXPECT: line=23 rule=stack-escape-engine severity=error message=Stack-backed value escapes via return value
// EXPECT: line=28 rule=stack-escape-engine severity=error message=Stack-backed value escapes via return value
// EXPECT: line=32 rule=stack-escape-engine severity=error message=Stack-backed value escapes via return value
// EXPECT: line=36 rule=stack-escape-engine severity=error message=Stack-backed value escapes via return value
// EXPECT: line=40 rule=stack-escape-engine severity=error message=Stack-backed value escapes via return value
