// zwanzig-disable: unused-decl
const std = @import("std");
const posix = std.posix;

// The conditions say nothing about the state, so only the resource tells the paths apart.

extern fn cond() bool;

pub fn leak(allocator: std.mem.Allocator) !void {
    if (cond()) {
        const buf = try allocator.alloc(u8, 1);
        buf[0] = 1;
    }
}

pub fn twice(fd: posix.fd_t) void {
    if (cond()) _ = posix.system.close(fd);
    if (cond()) _ = posix.system.close(fd);
}

const Item = union(enum) { owned: []u8, borrowed };

pub fn captureOfEachItem(allocator: std.mem.Allocator, items: []Item) void {
    for (items) |item| switch (item) {
        .owned => |bytes| allocator.free(bytes),
        .borrowed => {},
    };
}

// EXPECT: line=11 rule=store-violations-engine severity=error message=resource leak
// EXPECT: line=18 rule=store-violations-engine severity=error message=double-close
