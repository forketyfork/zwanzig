// zwanzig-disable: unused-decl
const std = @import("std");

pub fn leavesLongOnes(allocator: std.mem.Allocator, n: usize) !void {
    const buf = try allocator.alloc(u8, n);
    if (buf.len > 9) return;
    allocator.free(buf);
}

// EXPECT: line=5 rule=store-violations-engine severity=error message=resource leak
