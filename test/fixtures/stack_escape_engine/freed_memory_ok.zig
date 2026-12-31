// EXPECT: none
// The memory outlives the `defer`, or no `defer` frees it.
const std = @import("std");
const Allocator = std.mem.Allocator;
const Node = struct { base: u32 };
const Result = struct { arena: std.heap.ArenaAllocator, root: *Node };

fn arenaMovesOut(gpa: Allocator) !Result {
    var arena = std.heap.ArenaAllocator.init(gpa);
    errdefer arena.deinit();
    const root = try arena.allocator().create(Node);
    return .{ .arena = arena, .root = root };
}

fn copiedOut(gpa: Allocator) ![]u8 {
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    const text = try arena.allocator().dupe(u8, "abc");
    return gpa.dupe(u8, text);
}

fn ownedSlice(gpa: Allocator) ![]u8 {
    var list: std.ArrayList(u8) = .empty;
    defer list.deinit(gpa);
    try list.appendSlice(gpa, "abc");
    return list.toOwnedSlice(gpa);
}

fn writerOwnedSlice(gpa: Allocator) ![]u8 {
    var out = std.Io.Writer.Allocating.init(gpa);
    defer out.deinit();
    try out.writer.writeAll("abc");
    return out.toOwnedSlice();
}

fn elementOfList(gpa: Allocator) ![]const u8 {
    var list: std.ArrayList([]const u8) = .empty;
    defer list.deinit(gpa);
    try list.append(gpa, try gpa.dupe(u8, "abc"));
    return list.items[0];
}

fn countOfList(gpa: Allocator) !usize {
    var list: std.ArrayList(u8) = .empty;
    defer list.deinit(gpa);
    try list.appendSlice(gpa, "abc");
    return list.items.len;
}

fn firstOfList(gpa: Allocator) !u8 {
    var list: std.ArrayList(u8) = .empty;
    defer list.deinit(gpa);
    try list.appendSlice(gpa, "abc");
    return list.items[0];
}

fn replacedList(gpa: Allocator) ![]u8 {
    var list: std.ArrayList(u8) = .empty;
    defer list.deinit(gpa);
    try list.appendSlice(gpa, "abc");
    const items = list.items;
    list = .empty;
    return items;
}

fn scopedArena(gpa: Allocator, out: *[]const u8) !void {
    {
        var arena = std.heap.ArenaAllocator.init(gpa);
        defer arena.deinit();
        const text = try arena.allocator().dupe(u8, "abc");
        std.log.info("{s}", .{text});
    }
    out.* = try gpa.dupe(u8, "abc");
}

fn callerList(gpa: Allocator, list: *std.ArrayList(u8)) ![]u8 {
    defer list.deinit(gpa);
    try list.appendSlice(gpa, "abc");
    return gpa.dupe(u8, list.items);
}

fn conditionalFree(gpa: Allocator, keep: bool) ![]u8 {
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer if (!keep) arena.deinit();
    return arena.allocator().dupe(u8, "abc");
}
