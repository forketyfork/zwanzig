// zwanzig-disable: unused-decl
const std = @import("std");
const Allocator = std.mem.Allocator;

// That a part of an allocation is empty is no reason not to release it.

extern fn num() usize;

const Item = struct { name: []u8 = &.{}, tags: []const u32 = &.{} };

pub fn emptyLine(allocator: Allocator) !void {
    const buf = try allocator.alloc(u8, 64);
    const line = buf[0..num()];
    if (line.len == 0) return;
    allocator.free(buf);
}

pub fn nothingLeft(allocator: Allocator) !void {
    const buf = try allocator.alloc(u8, 64);
    var rest = buf;
    while (true) {
        rest = rest[1..];
        if (rest.len == 0) break;
    }
}

pub fn trimmed(allocator: Allocator) !void {
    const buf = try allocator.alloc(u8, 64);
    const text = std.mem.trim(u8, buf, " ");
    if (text.len == 0) return;
    allocator.free(buf);
}

pub fn otherField(allocator: Allocator, tags: []const u32) !void {
    const name = try allocator.alloc(u8, 64);
    const item: Item = .{ .name = name, .tags = tags };
    if (item.tags.len == 0) return;
    allocator.free(item.name);
}

pub fn sentinelNeedsMemory(allocator: Allocator, text: []const u8) !void {
    const copy = try allocator.dupeZ(u8, text);
    if (copy.len > 0) allocator.free(copy);
}

pub fn sentinelInOptions(allocator: Allocator, n: usize) !void {
    const buf = try allocator.allocWithOptions(u8, n, null, 0);
    if (buf.len > 0) allocator.free(buf);
}

pub fn lengthChanged(allocator: Allocator) !void {
    var buf = try allocator.alloc(u8, 64);
    buf.len = num();
    if (buf.len == 0) return;
    allocator.free(buf);
}

// EXPECT: line=12 rule=store-violations-engine severity=error message=resource leak
// EXPECT: line=19 rule=store-violations-engine severity=error message=resource leak
// EXPECT: line=28 rule=store-violations-engine severity=error message=resource leak
// EXPECT: line=35 rule=store-violations-engine severity=error message=resource leak
// EXPECT: line=42 rule=store-violations-engine severity=error message=resource leak
// EXPECT: line=47 rule=store-violations-engine severity=error message=resource leak
// EXPECT: line=52 rule=store-violations-engine severity=error message=resource leak
