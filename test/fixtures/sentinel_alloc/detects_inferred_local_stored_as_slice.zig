// EXPECT: line=14 rule=sentinel-alloc severity=warning message=dupeZ allocates len+1 bytes
// EXPECT: line=20 rule=sentinel-alloc severity=warning message=dupeZ allocates len+1 bytes
// EXPECT: line=26 rule=sentinel-alloc severity=warning message=dupeZ allocates len+1 bytes
// EXPECT: line=33 rule=sentinel-alloc severity=warning message=dupeZ allocates len+1 bytes
// EXPECT: line=39 rule=sentinel-alloc severity=warning message=dupeZ allocates len+1 bytes
// EXPECT: line=44 rule=sentinel-alloc severity=warning message=dupeZ allocates len+1 bytes
const std = @import("std");

const Holder = struct {
    data: []u8,
};

pub fn structInit(allocator: std.mem.Allocator) !Holder {
    const content = try allocator.dupeZ(u8, "hello");
    return Holder{ .data = content };
}

pub fn fieldAssign(allocator: std.mem.Allocator, holder: *Holder) !void {
    var local: Holder = .{ .data = &.{} };
    const content = try allocator.dupeZ(u8, "hello");
    local.data = content;
    _ = holder;
}

pub fn annotatedAlias(allocator: std.mem.Allocator) !void {
    const content = try allocator.dupeZ(u8, "hello");
    const view: []u8 = content;
    defer allocator.free(view);
}

pub fn annotatedVarAssign(allocator: std.mem.Allocator) !void {
    var out: []u8 = &.{};
    const content = try allocator.dupeZ(u8, "hello");
    out = content;
    allocator.free(out);
}

pub fn appended(allocator: std.mem.Allocator, list: *std.ArrayList([]u8)) !void {
    const content = try allocator.dupeZ(u8, "hello");
    try list.append(allocator, content);
}

pub fn passedAsSlice(allocator: std.mem.Allocator) !void {
    const content = try allocator.dupeZ(u8, "hello");
    consume(allocator, content);
}

fn consume(allocator: std.mem.Allocator, owned: []u8) void {
    allocator.free(owned);
}
