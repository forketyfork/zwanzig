// EXPECT: none
// An allocator method copies the local buffer into new memory, which outlives the frame.
const std = @import("std");
const Allocator = std.mem.Allocator;

fn fill(buf: []u8) []u8 {
    @memset(buf, 'a');
    return buf[0..2];
}

fn dupeNamedAllocator(allocator: Allocator) ![]u8 {
    var buf: [8]u8 = undefined;
    return allocator.dupe(u8, fill(&buf));
}

fn dupeTryResult(allocator: Allocator) ![]u8 {
    var buf: [8]u8 = undefined;
    return allocator.dupe(u8, try std.fmt.bufPrint(&buf, "{d}", .{42}));
}

fn dupeParamOfAllocatorType(gpa: std.mem.Allocator) ![]u8 {
    var buf: [8]u8 = undefined;
    return gpa.dupe(u8, fill(&buf));
}

fn dupeAllocatorAlias(gpa: Allocator) ![]u8 {
    var buf: [8]u8 = undefined;
    return gpa.dupe(u8, &buf);
}

fn dupeAllocatorMethodResult(arena: *std.heap.ArenaAllocator) ![]u8 {
    var buf: [8]u8 = undefined;
    return arena.allocator().dupe(u8, fill(&buf));
}

fn dupePageAllocator() ![]u8 {
    var buf: [8]u8 = undefined;
    return std.heap.page_allocator.dupe(u8, fill(&buf));
}

fn dupeThroughLocal(gpa: Allocator) ![]u8 {
    var buf: [8]u8 = undefined;
    const copy = gpa.dupe(u8, fill(&buf));
    return copy;
}

fn printOfLocalBuffer(gpa: Allocator) ![]u8 {
    var buf: [8]u8 = undefined;
    return gpa.print("{s}", .{fill(&buf)});
}
