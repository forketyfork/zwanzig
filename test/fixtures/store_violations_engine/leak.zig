const std = @import("std");

fn foo(allocator: std.mem.Allocator) !void {
    var ptr = try allocator.alloc(u8, 1);
    _ = ptr;
}

// EXPECT: line=4 rule=store-violations-engine severity=error message=resource leak
// The exit of the function joins the leaking path with one that never allocated.
