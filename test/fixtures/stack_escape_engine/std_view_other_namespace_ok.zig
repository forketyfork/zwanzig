// EXPECT: none
// Only the standard library's functions count as view-returning. A function of the same name
// in a namespace of the project says nothing about where its result points.
const std = @import("std");

const fmt = struct {
    fn bufPrint(scratch: []u8, n: u32) []const u8 {
        scratch[0] = @intCast(n % 10);
        return "static";
    }
};

const mem = @import("project_mem.zig");

fn ownNamespace(n: u32) []const u8 {
    var buf: [32]u8 = undefined;
    return fmt.bufPrint(&buf, n);
}

fn importedNamespace() []const u8 {
    var buf: [32]u8 = undefined;
    return mem.sliceTo(&buf, 0);
}
