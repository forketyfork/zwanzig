// An allocator is recognized by its declared type, not only by its name, so what it creates
// is heap memory and the address of one of its fields does not point into the frame.

const std = @import("std");
const Allocator = std.mem.Allocator;
const mem = std.mem;

const Base = struct { tag: u8 };
const Node = struct { base: Base, value: u32 };

fn createCaught(gpa: std.mem.Allocator) *Base {
    const node = gpa.create(Node) catch @panic("oom");
    return &node.base;
}

fn createTried(gpa: std.mem.Allocator) !*Base {
    const node = try gpa.create(Node);
    return &node.base;
}

fn throughFileScopeAlias(block_arena: Allocator) !*Base {
    const node = try block_arena.create(Node);
    node.* = .{ .base = .{ .tag = 1 }, .value = 0 };
    return &node.base;
}

fn throughNamespaceAlias(arena: mem.Allocator) !*Base {
    const node = try arena.create(Node);
    return &node.base;
}

const Builder = struct {
    gpa: Allocator,

    fn add(self: *Builder) !*Base {
        const node = try self.gpa.create(Node);
        return &node.base;
    }
};

const Pool = *std.mem.Allocator;

fn throughPointerAlias(pool: Pool) !*Base {
    const node = try pool.create(Node);
    return &node.base;
}

fn annotatedLocal(backing: std.mem.Allocator) ![]u8 {
    const arena: Allocator = backing;
    const bytes = try arena.alloc(u8, 4);
    return bytes[1..];
}

// EXPECT: none
