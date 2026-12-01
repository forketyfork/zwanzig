// EXPECT: line=7 rule=deinit-lifecycle severity=warning message=both defer and errdefer
const std = @import("std");

fn run(allocator: std.mem.Allocator, len: usize) !void {
    const buffer = try allocator.alloc(u8, len);
    defer allocator.free(buffer);
    errdefer allocator.free(buffer);
}
