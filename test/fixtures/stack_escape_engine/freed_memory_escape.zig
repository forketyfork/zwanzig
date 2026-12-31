// Memory that a `defer` frees leaves the function.
const std = @import("std");
const Allocator = std.mem.Allocator;
const Node = struct { base: u32 };

fn copyInArena(gpa: Allocator) ![]u8 {
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    return arena.allocator().dupe(u8, "abc");
}

fn copyThroughAllocatorLocal(gpa: Allocator) ![]const u8 {
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    const allocator = arena.allocator();
    const text = try std.fmt.allocPrint(allocator, "{d}", .{1});
    return text[0..1];
}

fn itemsOfList(gpa: Allocator) ![]u8 {
    var list: std.ArrayList(u8) = .empty;
    defer list.deinit(gpa);
    try list.appendSlice(gpa, "abc");
    return list.items;
}

fn partOfItems(gpa: Allocator) ![]u8 {
    var list: std.ArrayList(u8) = .empty;
    defer list.deinit(gpa);
    try list.appendSlice(gpa, "abc");
    const head = list.items[0..1];
    return head;
}

fn listItself(gpa: Allocator) !std.ArrayList(u8) {
    var list: std.ArrayList(u8) = .empty;
    defer list.deinit(gpa);
    try list.appendSlice(gpa, "abc");
    return list;
}

fn listInArena(gpa: Allocator) ![]u8 {
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    const allocator = arena.allocator();
    var list: std.ArrayList(u8) = .empty;
    try list.appendSlice(allocator, "abc");
    return list.toOwnedSlice(allocator);
}

fn debugAllocator() !*Node {
    var debug: std.heap.DebugAllocator(.{}) = .init;
    defer _ = debug.deinit();
    return debug.allocator().create(Node);
}

fn writtenText(gpa: Allocator) ![]const u8 {
    var out = std.Io.Writer.Allocating.init(gpa);
    defer out.deinit();
    try out.writer.writeAll("abc");
    return out.written();
}

const Result = struct { arena: std.heap.ArenaAllocator, root: *Node };

fn arenaMovesButIsFreed(gpa: Allocator) !Result {
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    const root = try arena.allocator().create(Node);
    return .{ .arena = arena, .root = root };
}

const Cache = struct { text: []const u8, names: std.ArrayList([]const u8), gpa: Allocator };

fn stored(cache: *Cache) !void {
    var arena = std.heap.ArenaAllocator.init(cache.gpa);
    defer arena.deinit();
    const text = try arena.allocator().dupe(u8, "abc");
    cache.text = text;
    try cache.names.append(cache.gpa, text);
}

fn makeText(gpa: Allocator) ![]u8 {
    return gpa.dupe(u8, "abc");
}

fn helperWithArena(gpa: Allocator) ![]u8 {
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    return makeText(arena.allocator());
}

fn freedAtEndOfBlock(gpa: Allocator) ![]const u8 {
    var text: []const u8 = "";
    {
        var arena = std.heap.ArenaAllocator.init(gpa);
        defer arena.deinit();
        text = try arena.allocator().dupe(u8, "abc");
    }
    return text;
}

// EXPECT: line=9 rule=stack-escape-engine severity=error
// EXPECT: line=17 rule=stack-escape-engine severity=error
// EXPECT: line=24 rule=stack-escape-engine severity=error
// EXPECT: line=32 rule=stack-escape-engine severity=error
// EXPECT: line=39 rule=stack-escape-engine severity=error
// EXPECT: line=48 rule=stack-escape-engine severity=error
// EXPECT: line=54 rule=stack-escape-engine severity=error
// EXPECT: line=61 rule=stack-escape-engine severity=error
// EXPECT: line=70 rule=stack-escape-engine severity=error
// EXPECT: line=79 rule=stack-escape-engine severity=error
// EXPECT: line=80 rule=stack-escape-engine severity=error
// EXPECT: line=90 rule=stack-escape-engine severity=error
// EXPECT: line=100 rule=stack-escape-engine severity=error
