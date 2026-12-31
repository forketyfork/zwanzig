const std = @import("std");
// zwanzig-disable: unused-decl

// The `break` skips the rest of the body, so the only use after the release is behind the loop.

fn afterLoop(allocator: std.mem.Allocator, stop: bool) !void {
    const buf = try allocator.alloc(u8, 16);
    while (true) {
        if (stop) {
            allocator.free(buf);
            break;
        }
        std.mem.doNotOptimizeAway(buf);
    }
    std.mem.doNotOptimizeAway(buf);
}

// EXPECT: line=15 rule=store-violations-engine severity=error message=use after free
