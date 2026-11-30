// EXPECT: line=4 rule=identifier-style
// A function returning `type` is TitleCase unless it returns a namespace.

fn wrapper(comptime T: type) type {
    return struct { value: T };
}
