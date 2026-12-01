// A division inside a struct initializer, an array initializer or a bitwise operand belongs to its function.
// EXPECT: line=8 rule=divide-by-zero-engine severity=error message=division
// EXPECT: line=12 rule=divide-by-zero-engine severity=error message=division
// EXPECT: line=16 rule=divide-by-zero-engine severity=error message=division
const S = struct { v: i32 };

pub fn inStruct() S {
    return S{ .v = @as(i32, 1) / @as(i32, 0) };
}

pub fn inArray() [1]i32 {
    return [_]i32{@as(i32, 1) / @as(i32, 0)};
}

pub fn inBitOr() i32 {
    return (@as(i32, 1) / @as(i32, 0)) | 1;
}
