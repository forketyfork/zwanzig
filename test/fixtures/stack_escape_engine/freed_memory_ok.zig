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

// The debug allocator looks for leaks in `deinit`; memory in use stays valid.
fn debugAllocator() !*Node {
    var debug: std.heap.DebugAllocator(.{}) = .init;
    defer _ = debug.deinit();
    return debug.allocator().create(Node);
}


fn deferInOtherBranch(gpa: Allocator, bad: bool) ![]u8 {
    var list: std.ArrayList(u8) = .empty;
    try list.appendSlice(gpa, "x");
    if (bad) {
        defer list.deinit(gpa);
        return error.Bad;
    }
    return list.items;
}

fn deferInOtherProng(gpa: Allocator, kind: u8) !Result {
    var arena = std.heap.ArenaAllocator.init(gpa);
    const root = try arena.allocator().create(Node);
    switch (kind) {
        0 => {
            defer arena.deinit();
            return error.Bad;
        },
        else => return .{ .arena = arena, .root = root },
    }
}

fn deferInHandler(gpa: Allocator) !std.ArrayList(u8) {
    var list: std.ArrayList(u8) = .empty;
    list.appendSlice(gpa, "x") catch |err| {
        defer list.deinit(gpa);
        return err;
    };
    return list;
}

fn split(gpa: Allocator, text: []const u8) ![][]const u8 {
    var parts: std.ArrayList([]const u8) = .empty;
    try parts.append(gpa, text[0..1]);
    return parts.toOwnedSlice(gpa);
}

fn elementOfFreedSlice(gpa: Allocator, text: []const u8) ![]const u8 {
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    const parts = try split(arena.allocator(), text);
    return parts[0];
}

fn elementOfPart(gpa: Allocator, text: []const u8) ![]const u8 {
    var list: std.ArrayList([]const u8) = .empty;
    defer list.deinit(gpa);
    try list.append(gpa, text);
    return list.items[0..][0];
}

const Named = struct { name: []const u8, tmp: []const u8 };

fn fieldBehindElementPointer(gpa: Allocator, source: []const Named) ![]const u8 {
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    const copies = try arena.allocator().dupe(Named, source);
    const first = &copies[0];
    return first.name;
}

fn otherFieldOfElement(gpa: Allocator, name: []const u8) ![]const u8 {
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    var items: std.ArrayList(Named) = .empty;
    defer items.deinit(gpa);
    try items.append(gpa, .{ .name = name, .tmp = try arena.allocator().dupe(u8, "x") });
    const best = items.items[0];
    return best.name;
}

fn oneOfTwoElements(gpa: Allocator, name: []const u8) ![]const u8 {
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    var names: std.ArrayList([]const u8) = .empty;
    defer names.deinit(gpa);
    try names.append(gpa, name);
    try names.append(gpa, try arena.allocator().dupe(u8, "x"));
    return names.items[0];
}

const Holder = struct {
    list: std.ArrayList(u8),
    items: []u8,

    fn swapped(self: *Holder, gpa: Allocator) !void {
        var list: std.ArrayList(u8) = .empty;
        defer list.deinit(gpa);
        try list.appendSlice(gpa, "x");
        self.items = list.items;
        std.mem.swap(std.ArrayList(u8), &list, &self.list);
    }

    fn moved(self: *Holder, gpa: Allocator) !void {
        var list = std.array_list.Managed(u8).init(gpa);
        defer list.deinit();
        try list.appendSlice("x");
        self.items = list.items;
        self.list = list.moveToUnmanaged();
    }

    fn take(self: *Holder, list: *std.ArrayList(u8)) void {
        self.list = list.*;
        list.* = .empty;
    }

    fn taken(self: *Holder, gpa: Allocator) !void {
        var list: std.ArrayList(u8) = .empty;
        defer list.deinit(gpa);
        try list.appendSlice(gpa, "x");
        self.items = list.items;
        self.take(&list);
    }
};

fn copiedWhenScratch(gpa: Allocator, is_scratch: bool) ![]u8 {
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    const allocator = if (is_scratch) arena.allocator() else gpa;
    const text = try allocator.dupe(u8, "abc");
    if (is_scratch) return gpa.dupe(u8, text);
    return text;
}

fn ownedAfterItems(gpa: Allocator, out: *[]u8) ![]u8 {
    var list: std.ArrayList(u8) = .empty;
    defer list.deinit(gpa);
    try list.appendSlice(gpa, "x");
    const items = list.items;
    out.* = try list.toOwnedSlice(gpa);
    return items;
}
