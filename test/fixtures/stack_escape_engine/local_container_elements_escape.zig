// A pointer to a local is stored in a local container, and leaves the function with it.
const std = @import("std");
const Allocator = std.mem.Allocator;

fn ownedPointers(gpa: Allocator, n: u32) ![]*const u32 {
    var x = n;
    x += 1;
    var list: std.ArrayList(*const u32) = .empty;
    try list.append(gpa, &x);
    return list.toOwnedSlice(gpa);
}

fn listOfPointers(gpa: Allocator, n: u32) !std.ArrayList(*const u32) {
    var x = n;
    x += 1;
    var list: std.ArrayList(*const u32) = .empty;
    try list.append(gpa, &x);
    return list;
}

fn itemsOfPointers(gpa: Allocator, n: u32) ![]*const u32 {
    var x = n;
    x += 1;
    var list: std.ArrayList(*const u32) = .empty;
    try list.append(gpa, &x);
    return list.items;
}

fn onePointer(gpa: Allocator, n: u32) !*const u32 {
    var x = n;
    x += 1;
    var list: std.ArrayList(*const u32) = .empty;
    try list.append(gpa, &x);
    return list.items[0];
}

fn managedPointers(gpa: Allocator, n: u32) !std.array_list.Managed(*const u32) {
    var x = n;
    x += 1;
    var list = std.array_list.Managed(*const u32).init(gpa);
    try list.append(&x);
    return list;
}

fn mapValues(gpa: Allocator, n: u32) !std.AutoHashMap(u32, *const u32) {
    var x = n;
    x += 1;
    var map = std.AutoHashMap(u32, *const u32).init(gpa);
    try map.put(1, &x);
    return map;
}

// EXPECT: line=10 rule=stack-escape-engine severity=error
// EXPECT: line=18 rule=stack-escape-engine severity=error
// EXPECT: line=26 rule=stack-escape-engine severity=error
// EXPECT: line=34 rule=stack-escape-engine severity=error
// EXPECT: line=42 rule=stack-escape-engine severity=error
// EXPECT: line=50 rule=stack-escape-engine severity=error
