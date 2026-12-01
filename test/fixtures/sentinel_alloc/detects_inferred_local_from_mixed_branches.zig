// EXPECT: line=6 rule=sentinel-alloc severity=warning message=dupeZ allocates len+1 bytes
const std = @import("std");

pub fn pick(allocator: std.mem.Allocator, flag: bool) !void {
    // The branches are peer-resolved to []u8, so the sentinel is lost for the local.
    const s = if (flag) try allocator.dupeZ(u8, "a") else try allocator.dupe(u8, "b");
    defer allocator.free(s);
}
