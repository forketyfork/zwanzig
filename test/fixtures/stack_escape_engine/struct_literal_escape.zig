const Pair = struct { a: i8, b: i8 };
const Wrap = struct { p: *const Pair };

var counter: i8 = 0;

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

// EXPECT: line=7 rule=stack-escape-engine severity=error message=Stack-backed value escapes via return value
// EXPECT: line=11 rule=stack-escape-engine severity=error message=Stack-backed value escapes via return value
// EXPECT: line=15 rule=stack-escape-engine severity=error message=Stack-backed value escapes via return value
// EXPECT: line=20 rule=stack-escape-engine severity=error message=Stack-backed value escapes via return value
// EXPECT: line=25 rule=stack-escape-engine severity=error message=Stack-backed value escapes via return value
// EXPECT: line=29 rule=stack-escape-engine severity=error message=Stack-backed value escapes via return value
