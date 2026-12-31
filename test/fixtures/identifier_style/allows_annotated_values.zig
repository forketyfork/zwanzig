// EXPECT: none
// A constant with an annotation is a type only when the annotation is `type` (#320).
const std = @import("std");

const allocator: std.mem.Allocator = std.testing.allocator;

test "alloc" {
    const buf = try allocator.alloc(u8, 4);
    defer allocator.free(buf);
}
