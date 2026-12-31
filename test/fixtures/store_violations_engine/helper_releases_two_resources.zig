// zwanzig-disable: unused-decl
const std = @import("std");
const system = std.posix.system;

fn close(fd: std.posix.fd_t) void {
    _ = system.close(fd);
}

pub fn closeBoth(a: std.posix.fd_t, b: std.posix.fd_t) void {
    close(a);
    close(b);
}

pub fn closeBothOnError(a: std.posix.fd_t, b: std.posix.fd_t) !void {
    errdefer {
        close(a);
        close(b);
    }
    try use(a, b);
}

fn use(a: std.posix.fd_t, b: std.posix.fd_t) !void {
    if (a == b) return error.SameFile;
}

const Node = struct { name: []u8 };

fn destroy(allocator: std.mem.Allocator, node: *Node) void {
    allocator.free(node.name);
    allocator.destroy(node);
}

pub fn destroyBoth(allocator: std.mem.Allocator, a: *Node, b: *Node) void {
    destroy(allocator, a);
    destroy(allocator, b);
}

pub fn destroyBothInDefer(allocator: std.mem.Allocator, a: *Node, b: *Node) !void {
    defer destroy(allocator, a);
    defer destroy(allocator, b);
    try use(1, 2);
}

fn release(allocator: std.mem.Allocator, memory: []u8) void {
    allocator.free(memory);
}

pub fn releaseTwice(allocator: std.mem.Allocator) !void {
    const memory = try allocator.alloc(u8, 4);
    release(allocator, memory);
    release(allocator, memory);
}

fn releaseThroughHelper(allocator: std.mem.Allocator, memory: []u8) void {
    defer release(allocator, memory);
    if (memory.len == 0) return;
    memory[0] = 0;
}

pub fn releaseTwiceThroughHelper(allocator: std.mem.Allocator) !void {
    const memory = try allocator.alloc(u8, 4);
    releaseThroughHelper(allocator, memory);
    release(allocator, memory);
}

const Counted = struct { count: u32, name: []const u8 };

fn dropReference(allocator: std.mem.Allocator, counted: *Counted) void {
    counted.count -= 1;
    if (counted.count > 0) return;
    allocator.destroy(counted);
}

pub fn useAfterDroppedReference(allocator: std.mem.Allocator, counted: *Counted) usize {
    counted.count += 1;
    dropReference(allocator, counted);
    return counted.name.len;
}

fn finish(allocator: std.mem.Allocator, memory: []u8, is_owner: bool) void {
    if (!is_owner) return;
    allocator.free(memory);
}

pub fn stillOwned(allocator: std.mem.Allocator) !u8 {
    const memory = try allocator.alloc(u8, 4);
    defer allocator.free(memory);
    finish(allocator, memory, false);
    return memory[0];
}

// EXPECT: line=51 rule=store-violations-engine severity=error message=use after free
// EXPECT: line=63 rule=store-violations-engine severity=error message=use after free
