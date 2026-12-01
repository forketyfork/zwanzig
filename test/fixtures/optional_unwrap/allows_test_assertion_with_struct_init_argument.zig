// An unwrap inside a struct initializer argument of a test assertion is intentional.
// EXPECT: none
const std = @import("std");

const S = struct { v: u8 };

test "assertion" {
    const maybe: ?u8 = null;
    try std.testing.expectEqual(S{ .v = 1 }, S{ .v = maybe.? });
}
