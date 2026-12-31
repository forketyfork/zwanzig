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
