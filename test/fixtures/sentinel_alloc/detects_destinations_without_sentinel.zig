// A slice without the sentinel receives each marked allocation.
// EXPECT: line=26 rule=sentinel-alloc severity=warning
// EXPECT: line=31 rule=sentinel-alloc severity=warning
// EXPECT: line=36 rule=sentinel-alloc severity=warning
// EXPECT: line=40 rule=sentinel-alloc severity=warning
// EXPECT: line=47 rule=sentinel-alloc severity=warning
// EXPECT: line=54 rule=sentinel-alloc severity=warning
// EXPECT: line=60 rule=sentinel-alloc severity=warning
// EXPECT: line=65 rule=sentinel-alloc severity=warning
// EXPECT: line=69 rule=sentinel-alloc severity=warning
// EXPECT: line=74 rule=sentinel-alloc severity=warning
// EXPECT: line=79 rule=sentinel-alloc severity=warning
// EXPECT: line=85 rule=sentinel-alloc severity=warning
// EXPECT: line=94 rule=sentinel-alloc severity=warning
// EXPECT: line=101 rule=sentinel-alloc severity=warning
// EXPECT: line=109 rule=sentinel-alloc severity=warning
// EXPECT: line=116 rule=sentinel-alloc severity=warning
// EXPECT: line=123 rule=sentinel-alloc severity=warning
// EXPECT: line=133 rule=sentinel-alloc severity=warning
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

extern fn openC(path: [*:0]const u8) c_int;

pub fn passedToC(gpa: std.mem.Allocator) ![]const u8 {
    const s = try gpa.dupeZ(u8, "abc"); // lost
    _ = openC(s);
    _ = openC(s.ptr);
    return s;
}

pub fn readByHelper(gpa: std.mem.Allocator) ![]const u8 {
    const s = try gpa.dupeZ(u8, "abc"); // lost
    show(s);
    return s;
}

fn show(s: [:0]const u8) void {
    std.debug.print("{s}\n", .{s});
}

pub fn freedAtOnce(gpa: std.mem.Allocator, flag: bool, other: []u8) !void {
    gpa.free(if (flag) try gpa.dupeZ(u8, "abc") else other); // lost
}
