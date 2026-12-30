const std = @import("std");
const main = @import("main.zig");

pub const Bytes = []const u8;
pub const Buffer = [4]u8;
pub const Allocator = std.mem.Allocator;

pub const Node = struct {
    base: u32,

    pub fn create(gpa: Allocator) !*Node {
        return gpa.create(Node);
    }
};

pub fn makeBuffer(seed: u8) Buffer {
    return @splat(seed);
}

pub fn root() main {
    return .{};
}

pub fn head(buf: []u8) []u8 {
    buf[0] = 0;
    return buf[0..1];
}
