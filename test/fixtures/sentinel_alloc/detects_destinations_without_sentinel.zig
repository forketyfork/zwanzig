// A slice without the sentinel certainly owns each marked allocation.
// EXPECT: line=23 rule=sentinel-alloc severity=warning
// EXPECT: line=28 rule=sentinel-alloc severity=warning
// EXPECT: line=33 rule=sentinel-alloc severity=warning
// EXPECT: line=37 rule=sentinel-alloc severity=warning
// EXPECT: line=44 rule=sentinel-alloc severity=warning
// EXPECT: line=51 rule=sentinel-alloc severity=warning
// EXPECT: line=57 rule=sentinel-alloc severity=warning
// EXPECT: line=62 rule=sentinel-alloc severity=warning
// EXPECT: line=66 rule=sentinel-alloc severity=warning
// EXPECT: line=71 rule=sentinel-alloc severity=warning
// EXPECT: line=76 rule=sentinel-alloc severity=warning
// EXPECT: line=82 rule=sentinel-alloc severity=warning
// EXPECT: line=91 rule=sentinel-alloc severity=warning
// EXPECT: line=98 rule=sentinel-alloc severity=warning
// EXPECT: line=106 rule=sentinel-alloc severity=warning
const std = @import("std");

const Bytes = []u8;
const Entry = struct { name: []const u8, path: ?[:0]const u8 = null };

pub fn aliasType(gpa: std.mem.Allocator) !void {
    const s: Bytes = try gpa.dupeZ(u8, "a"); // lost
    gpa.free(s);
}

pub fn fields(gpa: std.mem.Allocator, entry: *Entry) !void {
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

pub fn nestedIf(gpa: std.mem.Allocator, k: u8) !void {
    const s = if (k == 0) try gpa.dupeZ(u8, "a") else if (k == 1) try gpa.dupe(u8, "b") else try gpa.dupe(u8, "c"); // lost
    gpa.free(s);
}

pub fn appendedEntry(gpa: std.mem.Allocator, list: *std.ArrayList(Entry)) !void {
    try list.append(gpa, .{ .name = try gpa.dupeZ(u8, "a") }); // lost
}

pub fn arrayLiteral(gpa: std.mem.Allocator) !void {
    const names: []const []const u8 = &.{try gpa.dupeZ(u8, "a")}; // lost
    gpa.free(names[0]);
}

pub fn returnedPart(gpa: std.mem.Allocator, n: usize) ![]u8 {
    const s = try gpa.dupeZ(u8, "abc"); // lost
    return s[0..n];
}

pub fn freedOnError(gpa: std.mem.Allocator, entry: *Entry) !void {
    const s = try gpa.dupeZ(u8, "abc"); // lost
    errdefer gpa.free(s);
    entry.name = s;
}

pub fn freedOnOnePath(gpa: std.mem.Allocator, bad: bool) ![]const u8 {
    const s = try gpa.dupeZ(u8, "abc"); // lost
    if (bad) {
        gpa.free(s);
        return error.Bad;
    }
    return s;
}

pub fn freedView(gpa: std.mem.Allocator) !void {
    const s = try gpa.dupeZ(u8, "abc"); // lost
    const v: []u8 = s;
    const w = v;
    gpa.free(w);
}

pub fn freedByCallee(gpa: std.mem.Allocator) !void {
    release(gpa, try gpa.dupeZ(u8, "abc")); // lost
}

fn release(gpa: std.mem.Allocator, bytes: []u8) void {
    gpa.free(bytes);
}

test "std allocators are known" {
    const s: []u8 = try std.testing.allocator.dupeZ(u8, "a"); // lost
    std.testing.allocator.free(s);
}
