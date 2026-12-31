const std = @import("std");
const Allocator = std.mem.Allocator;
// zwanzig-disable: unused-decl

fn array(allocator: Allocator) void {
    var buf: [4]u8 = undefined;
    allocator.free(&buf);
}

fn sliceOfArray(allocator: Allocator) void {
    var buf: [4]u8 = undefined;
    const slice = buf[0..2];
    allocator.free(slice);
}

fn arrayLiteral(allocator: Allocator) void {
    const bytes: []const u8 = &.{ 1, 2 };
    allocator.free(bytes);
}

// CONFIG: {"use_widening": false}
// EXPECT: line=7 rule=store-violations-engine severity=error message=free without tracked allocation
// EXPECT: line=13 rule=store-violations-engine severity=error message=free without tracked allocation
// EXPECT: line=18 rule=store-violations-engine severity=error message=free without tracked allocation
