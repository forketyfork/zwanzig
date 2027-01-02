// The value stays null only without an iteration. In a test, the panic of the unwrap is the
// assertion that there was one.
const std = @import("std");

test "last item" {
    const items = try std.testing.allocator.dupe(u8, "abc");
    defer std.testing.allocator.free(items);
    var last: ?u8 = null;
    for (items) |item| last = item;
    try std.testing.expect(last.? == 'c');
    const value = last.?;
    try std.testing.expectEqual('c', value);
}

// EXPECT: none
