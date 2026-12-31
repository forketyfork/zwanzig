const std = @import("std");
// zwanzig-disable: unused-decl

// The value of a `break` goes to the code around the block.

fn passedOn(allocator: std.mem.Allocator) !void {
    const buf = blk: {
        const p = try allocator.alloc(u8, 4);
        break :blk p;
    };
    allocator.free(buf);
}

fn freedBefore(allocator: std.mem.Allocator) !void {
    const buf = blk: {
        const p = try allocator.alloc(u8, 4);
        allocator.free(p);
        break :blk p;
    };
    std.mem.doNotOptimizeAway(buf);
}

// CONFIG: {"use_widening": false}
// EXPECT: line=18 rule=store-violations-engine severity=error message=use after free
