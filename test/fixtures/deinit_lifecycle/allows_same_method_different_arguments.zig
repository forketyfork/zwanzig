// EXPECT: none
const std = @import("std");

fn parse(allocator: std.mem.Allocator, len: usize, name: []const u8) ![]u8 {
    const contents = try allocator.alloc(u8, len);
    defer allocator.free(contents);

    const owned = try allocator.dupe(u8, name);
    errdefer allocator.free(owned);

    return owned;
}
