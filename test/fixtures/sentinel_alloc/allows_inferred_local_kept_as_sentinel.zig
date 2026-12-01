// EXPECT: none
const std = @import("std");

const Holder = struct {
    path: [:0]const u8,
};

pub fn returned(allocator: std.mem.Allocator) ![:0]u8 {
    const path_z = try allocator.dupeZ(u8, "a");
    return path_z;
}

pub fn alias(allocator: std.mem.Allocator) ![:0]u8 {
    const path_z = try allocator.dupeZ(u8, "a");
    const same = path_z;
    return same;
}

pub fn stored(allocator: std.mem.Allocator) !Holder {
    const path_z = try allocator.dupeZ(u8, "a");
    return Holder{ .path = path_z };
}

pub fn assigned(allocator: std.mem.Allocator, holder: *Holder) !void {
    var local: Holder = .{ .path = "" };
    const path_z = try allocator.dupeZ(u8, "a");
    local.path = path_z;
    _ = holder;
}

pub fn cast(allocator: std.mem.Allocator) ![:0]u8 {
    const path_z = try allocator.dupeZ(u8, "a");
    return @as([:0]u8, path_z);
}
