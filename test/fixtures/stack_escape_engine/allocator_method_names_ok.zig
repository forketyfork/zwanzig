// EXPECT: none
// Results of allocating methods that Zig 0.16 and 0.17 add (`alignedAlloc`, `print`,
// `alignedCreate`) are heap memory.
const std = @import("std");
const Allocator = std.mem.Allocator;

fn alignedAllocElement(gpa: Allocator) !*u8 {
    const bytes = try gpa.alignedAlloc(u8, null, 4);
    return &bytes[0];
}

fn printElement(gpa: Allocator, n: u32) !*u8 {
    const text = try gpa.print("{d}", .{n});
    return &text[0];
}

fn alignedCreateField(gpa: Allocator) !*u32 {
    const pair = try gpa.alignedCreate(struct { a: u32 }, null);
    return &pair.a;
}
