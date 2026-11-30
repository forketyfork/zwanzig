// EXPECT: line=5 rule=identifier-style
// EXPECT: line=9 rule=identifier-style
// A function returning `type` is TitleCase unless every return gives a namespace.

fn wrapper(comptime T: type) type {
    return struct { value: T };
}

fn mixedReturns(comptime flag: bool) type {
    if (flag) return struct { value: u8 };
    return struct {};
}
