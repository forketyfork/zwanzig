const std = @import("std");
const Allocator = std.mem.Allocator;
// zwanzig-disable: unused-decl

const Map = struct {
    /// Points behind a header of 8 bytes.
    data: [*]align(8) u8,

    fn deinit(self: *Map, allocator: Allocator, len: usize) void {
        const all: []align(8) u8 = @alignCast((self.data - 8)[0 .. len + 8]);
        allocator.free(all);
    }

    fn deinitCast(self: *Map, allocator: Allocator, len: usize) void {
        const all = @as([*]align(8) u8, @ptrCast(@alignCast(self.header())))[0..len];
        allocator.free(all);
    }

    fn header(self: *Map) *u64 {
        return @ptrCast(@alignCast(self.data - 8));
    }
};

fn emptySlices(allocator: Allocator) void {
    const text: []const u8 = "";
    allocator.free(text);
    const bytes = &[_]u8{};
    allocator.free(bytes);
    const none: []u8 = &.{};
    defer allocator.free(none);
}

fn heapFallback(allocator: Allocator, big: bool) !void {
    var stack: [16]u8 = undefined;
    var buf: []u8 = &stack;
    if (big) buf = try allocator.alloc(u8, 100);
    defer if (big) allocator.free(buf);
    buf[0] = 1;
}

fn heapFallbackBySize(allocator: Allocator, n: usize) !void {
    var stack: [16]u8 = undefined;
    const buf = if (n > stack.len) try allocator.alloc(u8, n) else stack[0..n];
    buf[0] = 1;
    if (n > stack.len) allocator.free(buf);
}

fn arrayWithoutElements(allocator: Allocator) void {
    const none: [0]u8 = undefined;
    allocator.free(&none);
}

// CONFIG: {"use_widening": false}
// EXPECT: none
