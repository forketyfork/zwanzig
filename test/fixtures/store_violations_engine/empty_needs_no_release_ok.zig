// zwanzig-disable: unused-decl
const std = @import("std");
const Allocator = std.mem.Allocator;

// A slice without elements needs no release.

const Holder = struct { buf: []u8 };

extern fn cond() bool;

pub fn maybeAllocated(allocator: Allocator) !void {
    var buf: []u8 = &.{};
    if (cond()) buf = try allocator.alloc(u8, 1);
    if (buf.len > 0) allocator.free(buf);
}

pub fn otherName(allocator: Allocator, n: usize) !void {
    var buf: []u8 = &.{};
    if (cond()) {
        const new = try allocator.alloc(u8, n);
        buf = new;
    }
    if (buf.len != 0) allocator.free(buf);
}

pub fn earlyReturn(allocator: Allocator, n: usize) !void {
    const buf = try allocator.alloc(u8, n);
    if (buf.len == 0) return;
    allocator.free(buf);
}

pub fn inHolder(allocator: Allocator, n: usize) !void {
    const buf = try allocator.alloc(u8, n);
    const holder: Holder = .{ .buf = buf };
    if (holder.buf.len > 0) allocator.free(holder.buf);
}

// EXPECT: none
