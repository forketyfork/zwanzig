// A labeled `catch` block that breaks with a plain slice merges `[]u8` into the local.
// EXPECT: line=6 rule=sentinel-alloc severity=warning message=dupeZ allocates len+1 bytes
const std = @import("std");

fn show(allocator: std.mem.Allocator, path: []const u8, fallback: []u8) void {
    const text = allocator.dupeZ(u8, path) catch blk: {
        std.log.warn("out of memory", .{});
        break :blk fallback;
    };
    std.log.info("{s}", .{text});
}
