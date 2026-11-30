// EXPECT: line=4 rule=identifier-style
// EXPECT: line=8 rule=identifier-style

fn sizeOfComptime(comptime t: type) usize {
    return @sizeOf(t);
}

fn sizeOfImplicit(elem_type: type) usize {
    return @sizeOf(elem_type);
}
