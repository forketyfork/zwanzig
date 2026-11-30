// EXPECT: line=6 rule=identifier-style
// EXPECT: line=7 rule=identifier-style
// EXPECT: line=8 rule=identifier-style

fn Elem(comptime P: type, comptime S: type) type {
    const child = @typeInfo(P).pointer.child;
    const field_type = @FieldType(S, "a");
    const chosen: type = child;
    _ = field_type;
    return chosen;
}
