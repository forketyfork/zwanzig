const std = @import("std");
const Allocator = std.mem.Allocator;
// zwanzig-disable: unused-decl

fn array(allocator: Allocator) void {
    var buf = [_]u8{ 1, 2, 3 };
    allocator.free(&buf);
}

fn arrayLiteral(allocator: Allocator) void {
    const bytes: []const u8 = &.{ 1, 2 };
    allocator.free(bytes);
}

// CONFIG: {"use_widening": false}
// EXPECT: line=7 rule=store-violations-engine severity=error message=free without tracked allocation
// EXPECT: line=12 rule=store-violations-engine severity=error message=free without tracked allocation
