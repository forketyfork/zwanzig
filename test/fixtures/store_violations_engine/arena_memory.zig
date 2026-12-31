// zwanzig-disable: unused-decl
const std = @import("std");

pub fn readFromArena(gpa: std.mem.Allocator) !u8 {
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const allocator = arena.allocator();
    const palette = try allocator.alloc(u8, 3);
    @memset(palette, 0);
    return palette[0];
}

pub fn readFromBuffer() !u8 {
    var buffer: [64]u8 = undefined;
    var fixed: std.heap.FixedBufferAllocator = .init(&buffer);
    const allocator = fixed.allocator();
    const text = try std.fmt.allocPrint(allocator, "{d}", .{1});
    return text[0];
}

pub fn readFromHeap(allocator: std.mem.Allocator) !u8 {
    const palette = try allocator.alloc(u8, 3);
    @memset(palette, 0);
    return palette[0];
}

// CONFIG: {"use_widening": false}
// EXPECT: line=22 rule=store-violations-engine severity=error message=resource leak
