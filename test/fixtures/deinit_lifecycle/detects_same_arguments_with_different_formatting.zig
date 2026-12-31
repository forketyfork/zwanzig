// EXPECT: line=11 rule=deinit-lifecycle severity=warning message=both defer and errdefer
const std = @import("std");

const Holder = struct {
    buffer: []u8,
};

fn run(allocator: std.mem.Allocator, holder: Holder) !void {
    defer allocator.free(holder.buffer);
    // The same allocation, spelled with extra whitespace and a comment.
    errdefer allocator.free(holder
        // comment between tokens
        . buffer);
}
