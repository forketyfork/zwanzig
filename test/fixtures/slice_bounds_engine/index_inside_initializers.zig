// An index inside a struct initializer, an array initializer or a bitwise operand belongs to its function.
// EXPECT: line=9 rule=slice-bounds-engine severity=error message=definitely
// EXPECT: line=14 rule=slice-bounds-engine severity=error message=definitely
// EXPECT: line=19 rule=slice-bounds-engine severity=error message=definitely
const S = struct { b: u8 };

pub fn inStruct() S {
    const a = [_]u8{ 1, 2, 3 };
    return S{ .b = a[5] };
}

pub fn inArray() [1]u8 {
    const a = [_]u8{ 1, 2, 3 };
    return [_]u8{a[5]};
}

pub fn inBitOr() u8 {
    const a = [_]u8{ 1, 2, 3 };
    return a[5] | 1;
}
