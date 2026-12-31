const std = @import("std");
// zwanzig-disable: unused-decl

// The jump out of the handler ends the handling of the error, so the `errdefer` does not run at
// the `return`.

fn foo() !u8 {
    return error.Bad;
}

fn leavesBlock(allocator: std.mem.Allocator) !u8 {
    const p = try allocator.alloc(u8, 4);
    errdefer allocator.free(p);
    const n = blk: {
        break :blk foo() catch break :blk 0;
    };
    allocator.free(p);
    return n;
}

fn continuesLoop(allocator: std.mem.Allocator) !u8 {
    const p = try allocator.alloc(u8, 4);
    errdefer allocator.free(p);
    var n: u8 = 0;
    for (0..9) |_| {
        n += foo() catch continue;
    }
    allocator.free(p);
    return n;
}

extern fn cond() bool;

fn loopInHandler(allocator: std.mem.Allocator) !u8 {
    const p = try allocator.alloc(u8, 4);
    errdefer allocator.free(p);
    const n = foo() catch {
        while (cond()) {
            if (cond()) break;
        }
        allocator.free(p);
        return 0;
    };
    std.mem.doNotOptimizeAway(n);
    allocator.free(p);
    return 1;
}

// EXPECT: none
