// EXPECT: none
// Memory that outlives the function, or that may lie anywhere.
const std = @import("std");
const Allocator = std.mem.Allocator;
const FixedBufferAllocator = std.heap.FixedBufferAllocator;
const Node = struct { base: u32 };

fn overCallerBuffer(backing: []u8) FixedBufferAllocator {
    return FixedBufferAllocator.init(backing);
}

fn nodeInCallerBuffer(backing: []u8) !*Node {
    var fba = FixedBufferAllocator.init(backing);
    return fba.allocator().create(Node);
}

fn reassignedToCallerBuffer(backing: []u8) !*Node {
    var buf: [64]u8 = undefined;
    var fba = FixedBufferAllocator.init(&buf);
    fba = FixedBufferAllocator.init(backing);
    return fba.allocator().create(Node);
}

const Tree = struct { arena: std.heap.ArenaAllocator, root: *Node, names: [][]const u8 };

fn arenaMovesOut(gpa: Allocator) !Tree {
    var arena = std.heap.ArenaAllocator.init(gpa);
    errdefer arena.deinit();
    const allocator = arena.allocator();
    const root = try allocator.create(Node);
    const names = try allocator.alloc([]const u8, 2);
    names[0] = try allocator.dupe(u8, "a");
    names[1] = try std.fmt.allocPrint(allocator, "{d}", .{1});
    return .{ .arena = arena, .root = root, .names = names };
}

fn arenaState(gpa: Allocator) std.heap.ArenaAllocator.State {
    var arena = std.heap.ArenaAllocator.init(gpa);
    return arena.state;
}

fn fallbackMovesOut(gpa: Allocator) std.heap.StackFallbackAllocator(64) {
    return std.heap.stackFallback(64, gpa);
}

const Context = struct {
    arena: std.heap.ArenaAllocator,
    gpa: Allocator,

    fn allocator(self: *Context) Allocator {
        return self.arena.allocator();
    }

    fn node(self: *Context) !*Node {
        const made = try self.allocator().create(Node);
        return made;
    }

    fn field(self: *Context) !*u32 {
        const made = try self.arena.allocator().create(Node);
        return &made.base;
    }

    fn own(self: *Context) Allocator {
        const a = self.gpa;
        return a;
    }
};

fn nodeOfChildAllocator(gpa: Allocator) !*Node {
    var arena = std.heap.ArenaAllocator.init(gpa);
    const context: Context = .{ .arena = arena, .gpa = arena.allocator() };
    return context.gpa.create(Node);
}

fn copyForCaller(gpa: Allocator) ![]u8 {
    var buf: [64]u8 = undefined;
    var fba = FixedBufferAllocator.init(&buf);
    const text = try std.fmt.allocPrint(fba.allocator(), "{d}", .{1});
    return gpa.dupe(u8, text);
}

fn chosenAllocator(gpa: Allocator, other: ?Allocator) !*Node {
    var arena = std.heap.ArenaAllocator.init(gpa);
    const allocator = if (other) |known| known else arena.allocator();
    return allocator.create(Node);
}

fn countInBuffer(bytes: []const u8) !usize {
    var buf: [64]u8 = undefined;
    var list: std.ArrayList(u8) = .initBuffer(&buf);
    for (bytes) |byte| try list.appendBounded(byte);
    return list.items.len;
}

const Summary = struct { count: usize, first: u8, name: []const u8 };

fn scalarsOfList() Summary {
    var buf: [64]u8 = undefined;
    var list = std.ArrayList(u8).initBuffer(&buf);
    list.appendAssumeCapacity(1);
    const count = list.items.len;
    const first = list.items[0];
    return .{ .count = count, .first = first, .name = "" };
}

fn listOfCaller(gpa: Allocator) !std.ArrayList(u8) {
    var list: std.ArrayList(u8) = .empty;
    try list.append(gpa, 1);
    return list;
}

fn ownedByCaller(gpa: Allocator) ![]u8 {
    var buf: [64]u8 = undefined;
    var list: std.ArrayList(u8) = .initBuffer(&buf);
    list.appendAssumeCapacity(1);
    return list.toOwnedSlice(gpa);
}

fn managedOfCaller(gpa: Allocator) !std.array_list.Managed(u8) {
    var list = std.array_list.Managed(u8).init(gpa);
    try list.append(1);
    return list;
}

fn itemsOfManagedList(gpa: Allocator) ![]u8 {
    var arena = std.heap.ArenaAllocator.init(gpa);
    var list = std.array_list.Managed(u8).init(arena.allocator());
    try list.append(1);
    return list.items;
}

fn pageMemory() ![]u8 {
    var arena = std.heap.ArenaAllocator.init(std.heap.page_allocator);
    return arena.allocator().alloc(u8, 4);
}

fn unknownAllocator(source: anytype) !*Node {
    const allocator = source.makeAllocator();
    return allocator.create(Node);
}

fn debugAllocator() !*Node {
    var debug: std.heap.DebugAllocator(.{}) = .init;
    return debug.allocator().create(Node);
}
