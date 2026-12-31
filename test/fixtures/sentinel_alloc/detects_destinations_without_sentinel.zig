// The destination of the allocation is a slice type without the sentinel.
// EXPECT: line=17 rule=sentinel-alloc severity=warning
// EXPECT: line=22 rule=sentinel-alloc severity=warning
// EXPECT: line=27 rule=sentinel-alloc severity=warning
// EXPECT: line=31 rule=sentinel-alloc severity=warning
// EXPECT: line=36 rule=sentinel-alloc severity=warning
// EXPECT: line=43 rule=sentinel-alloc severity=warning
// EXPECT: line=50 rule=sentinel-alloc severity=warning
// EXPECT: line=56 rule=sentinel-alloc severity=warning
// EXPECT: line=65 rule=sentinel-alloc severity=warning
const std = @import("std");

const Bytes = []u8;
const Entry = struct { name: []const u8, path: ?[:0]const u8 = null };

pub fn aliasType(gpa: std.mem.Allocator) !void {
    const s: Bytes = try gpa.dupeZ(u8, "a"); // lost
    gpa.free(s);
}

pub fn optionalField(gpa: std.mem.Allocator, entry: *Entry) !void {
    entry.name = try gpa.dupeZ(u8, "a"); // lost
    entry.path = try gpa.dupeZ(u8, "b");
}

pub fn anonymousInit(gpa: std.mem.Allocator) !Entry {
    return .{ .name = try gpa.dupeZ(u8, "a") }; // lost
}

pub fn elements(gpa: std.mem.Allocator, names: [][]const u8, paths: [][:0]u8) !void {
    names[0] = try gpa.dupeZ(u8, "a"); // lost
    paths[0] = try gpa.dupeZ(u8, "b");
}

pub fn freedSubSlice(gpa: std.mem.Allocator) !void {
    const s = try gpa.dupeZ(u8, "abc"); // lost
    gpa.free(s[0..s.len]);
}

pub fn labeled(gpa: std.mem.Allocator, fallback: []u8, flag: bool) !void {
    const s = blk: {
        if (flag) break :blk fallback;
        break :blk try gpa.dupeZ(u8, "a"); // lost
    };
    gpa.free(s);
}

pub fn switched(gpa: std.mem.Allocator, flag: bool) ![]const u8 {
    return switch (flag) {
        true => try gpa.dupeZ(u8, "a"), // lost
        false => "b",
    };
}

pub fn handedOver(gpa: std.mem.Allocator, holder: *Entry) !void {
    const buf = try gpa.dupeZ(u8, "a"); // lost
    keep(holder, buf);
}

fn keep(holder: *Entry, name: []u8) void {
    holder.name = name;
}

pub fn passedOn(gpa: std.mem.Allocator) !void {
    const buf = try gpa.dupeZ(u8, "a"); // lost
    forward(gpa, buf);
}

fn forward(gpa: std.mem.Allocator, bytes: []u8) void {
    release(gpa, bytes);
}

fn release(gpa: std.mem.Allocator, bytes: []u8) void {
    gpa.free(bytes);
}
