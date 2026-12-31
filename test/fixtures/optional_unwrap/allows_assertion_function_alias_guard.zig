// An assertion called through a `const` guards like one called by its full name.
// EXPECT: none
const std = @import("std");
const assert = std.debug.assert;
const testing = std.testing;
const expect = testing.expect;
const isTrue = expect;

pub fn fileAlias(p: ?u8) u8 {
    assert(p != null);
    const x = p.?;
    return x;
}

pub fn aliasOfAlias(p: ?u8) !u8 {
    try isTrue(p != null);
    const x = p.?;
    return x;
}

pub fn localAlias(p: ?u8) !u8 {
    const expectEqual = std.testing.expectEqual;
    try expectEqual(3, p);
    const x = p.?;
    return x;
}

pub const Nested = struct {
    const check = @import("std").debug.assert;

    pub fn containerAlias(p: ?u8) u8 {
        check(p != null);
        const x = p.?;
        return x;
    }
};
