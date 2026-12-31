// A call can change a field. An assertion after it that contradicts what was known before the
// call does not make the code after the assertion unreachable.
// EXPECT: line=17 rule=divide-by-zero-engine severity=error message=division by zero
const std = @import("std");
const assert = std.debug.assert;

const Box = struct { value: ?u8 };

extern fn fill(box: *Box) void;

pub fn filledByCall(box: *Box, other: ?u8, d: u8) u8 {
    assert(box.value == null);
    fill(box);
    assert(box.value != null);
    if (other == null) return 1;
    const divisor: u8 = 0;
    return d / divisor;
}
