// EXPECT: none
// The elements that leave the function hold no pointer to a local.
const std = @import("std");
const Allocator = std.mem.Allocator;

fn callerPointers(gpa: Allocator, x: *u32) ![]*u32 {
    var list: std.ArrayList(*u32) = .empty;
    try list.append(gpa, x);
    return list.toOwnedSlice(gpa);
}

fn copies(gpa: Allocator, n: u32) ![]u32 {
    var x = n;
    x += 1;
    var list: std.ArrayList(u32) = .empty;
    try list.append(gpa, x);
    return list.toOwnedSlice(gpa);
}

fn usedHere(gpa: Allocator, n: u32) !usize {
    var x = n;
    x += 1;
    var list: std.ArrayList(*u32) = .empty;
    defer list.deinit(gpa);
    try list.append(gpa, &x);
    return list.items.len;
}

fn otherList(gpa: Allocator, n: u32, names: []const []const u8) ![][]const u8 {
    var x = n;
    x += 1;
    var scratch: std.ArrayList(*u32) = .empty;
    defer scratch.deinit(gpa);
    try scratch.append(gpa, &x);
    var result: std.ArrayList([]const u8) = .empty;
    for (names) |name| try result.append(gpa, name);
    return result.toOwnedSlice(gpa);
}

fn scalarOfElement(gpa: Allocator, n: u32) !u32 {
    var x = n;
    x += 1;
    var list: std.ArrayList(*u32) = .empty;
    defer list.deinit(gpa);
    try list.append(gpa, &x);
    return list.items[0].*;
}

fn clearedBetween(gpa: Allocator, words: []const []const u8) ![][]const u8 {
    var header: [4]u8 = undefined;
    header[0] = 1;
    var parts: std.ArrayList([]const u8) = .empty;
    try parts.append(gpa, &header);
    parts.clearRetainingCapacity();
    for (words) |word| try parts.append(gpa, word);
    return parts.toOwnedSlice(gpa);
}

fn poppedAgain(gpa: Allocator, n: u32) ![]*const u32 {
    var x = n;
    x += 1;
    var stack: std.ArrayList(*const u32) = .empty;
    try stack.append(gpa, &x);
    _ = stack.pop();
    return stack.toOwnedSlice(gpa);
}

fn ownedAndUsedAgain(gpa: Allocator, word: []const u8) ![][]const u8 {
    var header: [4]u8 = undefined;
    header[0] = 1;
    var parts: std.ArrayList([]const u8) = .empty;
    try parts.append(gpa, &header);
    gpa.free(try parts.toOwnedSlice(gpa));
    try parts.append(gpa, word);
    return parts.toOwnedSlice(gpa);
}

fn elementsReplaced(gpa: Allocator) ![][]const u8 {
    var header: [4]u8 = undefined;
    header[0] = 1;
    var parts: std.ArrayList([]const u8) = .empty;
    try parts.append(gpa, &header);
    for (parts.items) |*part| part.* = try gpa.dupe(u8, part.*);
    return parts.toOwnedSlice(gpa);
}

fn oneElementReplaced(gpa: Allocator) ![][]const u8 {
    var header: [4]u8 = undefined;
    header[0] = 1;
    var parts: std.ArrayList([]const u8) = .empty;
    try parts.append(gpa, &header);
    parts.items[0] = try gpa.dupe(u8, parts.items[0]);
    return parts.toOwnedSlice(gpa);
}

fn keyReplaced(gpa: Allocator) !std.StringHashMapUnmanaged(u32) {
    var key: [4]u8 = undefined;
    key[0] = 1;
    var map: std.StringHashMapUnmanaged(u32) = .empty;
    try map.put(gpa, &key, 1);
    map.getKeyPtr(&key).?.* = try gpa.dupe(u8, &key);
    return map;
}

fn replacedInOwnedSlice(gpa: Allocator, n: u32) ![][]const u8 {
    var buf: [16]u8 = undefined;
    var list: std.ArrayList([]const u8) = .empty;
    try list.append(gpa, try std.fmt.bufPrint(&buf, "{d}", .{n}));
    const parts = try list.toOwnedSlice(gpa);
    for (parts) |*part| part.* = try gpa.dupe(u8, part.*);
    return parts;
}

fn copyAll(gpa: Allocator, parts: [][]const u8) !void {
    for (parts) |*part| part.* = try gpa.dupe(u8, part.*);
}

fn replacedByHelper(gpa: Allocator, n: u32) !std.ArrayList([]const u8) {
    var buf: [16]u8 = undefined;
    var list: std.ArrayList([]const u8) = .empty;
    try list.append(gpa, try std.fmt.bufPrint(&buf, "{d}", .{n}));
    try copyAll(gpa, list.items);
    return list;
}

fn elementOfCaller(gpa: Allocator, n: u32, others: []const *const u32) !*const u32 {
    var x = n;
    x += 1;
    var list: std.ArrayList(*const u32) = .empty;
    try list.append(gpa, &x);
    try list.appendSlice(gpa, others);
    return list.items[1];
}

fn oneOfTwoStores(gpa: Allocator, n: u32, other: *const u32) !*const u32 {
    var x = n;
    x += 1;
    var list: std.ArrayList(*const u32) = .empty;
    try list.append(gpa, other);
    try list.append(gpa, &x);
    return list.items[0];
}

const Entry = struct { name: []const u8, count: *const u32 };

fn otherFieldOfOwnedElement(gpa: Allocator, n: u32, name: []const u8) ![]const u8 {
    var x = n;
    x += 1;
    var list: std.ArrayList(Entry) = .empty;
    try list.append(gpa, .{ .name = name, .count = &x });
    const entries = try list.toOwnedSlice(gpa);
    return entries[0].name;
}

fn otherPartOfTuple(gpa: Allocator, n: u32, other: *const u32) !*const u32 {
    var x = n;
    x += 1;
    var list: std.ArrayList(struct { *const u32, *const u32 }) = .empty;
    try list.append(gpa, .{ other, &x });
    return list.items[0].@"0";
}
