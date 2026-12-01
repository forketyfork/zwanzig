// EXPECT: line=6 rule=sentinel-alloc severity=warning message=dupeZ allocates len+1 bytes
// EXPECT: line=11 rule=sentinel-alloc severity=warning message=dupeZ allocates len+1 bytes
const std = @import("std");

pub fn direct(allocator: std.mem.Allocator) ![]u8 {
    const content = try allocator.dupeZ(u8, "hello");
    return content;
}

pub fn viaAlias(allocator: std.mem.Allocator) ![]const u8 {
    const content = try allocator.dupeZ(u8, "hello");
    const same = content;
    return same;
}
