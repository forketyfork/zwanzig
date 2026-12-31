// EXPECT: line=8 rule=identifier-style message=payload 'int' should use PascalCase
// EXPECT: line=9 rule=identifier-style message=payload 'inner_type' should use PascalCase
// EXPECT: line=14 rule=identifier-style message=type parameter 'kind' should use PascalCase
// EXPECT: line=14 rule=identifier-style message=type-returning function 'wrap_type' should use PascalCase

pub fn total(comptime Maybe: ?type) usize {
    var n: usize = 0;
    inline for (.{ u8, u16 }) |int| n += @sizeOf(int);
    if (Maybe) |inner_type| n += @sizeOf(inner_type);
    return n;
}

// The next line has two names that are wrong.
pub fn apply(comptime kind: type, comptime wrap_type: fn (type) type) usize {
    return @sizeOf(wrap_type(kind));
}
