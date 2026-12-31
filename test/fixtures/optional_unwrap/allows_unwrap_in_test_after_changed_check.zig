// The call can set the optional to null, and nothing shows that it does. The path where the second
// check finds null is no evidence.
// EXPECT: none
// CONFIG: {"use_widening": false}
const std = @import("std");
extern fn log() void;
var current: ?u8 = 5;

test "checked again after a call" {
    try std.testing.expect(current != null);
    log();
    if (current != null) log();
    const value = current.?;
    try std.testing.expectEqual(5, value);
}
