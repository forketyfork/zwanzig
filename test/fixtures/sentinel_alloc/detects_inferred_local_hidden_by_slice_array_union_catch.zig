// EXPECT: line=12 rule=sentinel-alloc severity=warning message=dupeZ allocates len+1 bytes
// EXPECT: line=17 rule=sentinel-alloc severity=warning message=dupeZ allocates len+1 bytes
// EXPECT: line=23 rule=sentinel-alloc severity=warning message=dupeZ allocates len+1 bytes
// EXPECT: line=28 rule=sentinel-alloc severity=warning message=dupeZ allocates len+1 bytes
const std = @import("std");

const Owner = union(enum) {
    data: []u8,
};

pub fn sliced(allocator: std.mem.Allocator) ![]u8 {
    const s = try allocator.dupeZ(u8, "hello");
    return s[0..];
}

pub fn arrayElement(allocator: std.mem.Allocator) !void {
    const content = try allocator.dupeZ(u8, "hello");
    const owned = [1][]u8{content};
    allocator.free(owned[0]);
}

pub fn unionField(allocator: std.mem.Allocator) !Owner {
    const content = try allocator.dupeZ(u8, "hello");
    return @unionInit(Owner, "data", content);
}

pub fn catchFallback(allocator: std.mem.Allocator) !void {
    const s = allocator.dupeZ(u8, "a") catch try allocator.dupe(u8, "b");
    allocator.free(s);
}
