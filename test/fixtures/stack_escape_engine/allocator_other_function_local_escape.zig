// A local's type comes from the declaration visible at the reference, not from a same-named local
// in another function. `pool` in `notAnAllocator` is a parameter that is not an allocator, so
// the by-value result of `pool.create()` is stored in the frame.

const std = @import("std");

const Base = struct { tag: u8 };
const Node = struct { base: Base, value: u32 };

const Factory = struct {
    fn create(self: Factory) Node {
        _ = self;
        return .{ .base = .{ .tag = 0 }, .value = 0 };
    }
};

fn withAllocator() !void {
    const pool: std.mem.Allocator = std.heap.page_allocator;
    const node = try pool.create(Node);
    pool.destroy(node);
}

fn notAnAllocator(pool: Factory) *Base {
    const node = pool.create();
    return &node.base;
}

fn otherLocal() *Base {
    const pool = Factory{};
    const node = pool.create();
    return &node.base;
}

// EXPECT: line=25 rule=stack-escape-engine severity=error message=Stack-backed value escapes via return value
// EXPECT: line=31 rule=stack-escape-engine severity=error message=Stack-backed value escapes via return value
