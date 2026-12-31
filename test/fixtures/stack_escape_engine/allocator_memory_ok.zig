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

const smp = std.heap.smp_allocator;

fn fieldOfAliasedAllocator() !*u32 {
    const node = try smp.create(Node);
    return &node.base;
}

fn fieldOfLocalAlias() !*u32 {
    const memory = std.heap.c_allocator;
    const node = try memory.create(Node);
    return &node.base;
}

fn swappedOrigins(gpa: Allocator, parts: []const []const u8) ![]const u8 {
    var line: []const u8 = "";
    var previous: []const u8 = try std.mem.join(gpa, ",", parts);
    for (parts) |_| {
        const t = line;
        line = previous;
        previous = t;
    }
    return line;
}

fn swappedAllocators(gpa: Allocator, parts: []const []const u8) ![]u8 {
    var fba = FixedBufferAllocator.init(&global_buffer);
    var a = fba.allocator();
    var b = gpa;
    for (parts) |_| {
        const t = a;
        a = b;
        b = t;
    }
    return a.alloc(u8, 1);
}

var global_buffer: [64]u8 = undefined;

fn elementOfBufferList(gpa: Allocator) ![]const u8 {
    var buf: [4][]const u8 = undefined;
    var list = std.ArrayList([]const u8).initBuffer(&buf);
    list.appendAssumeCapacity(try gpa.dupe(u8, "x"));
    return list.items[0];
}

fn fieldOfPointerInBufferList(gpa: Allocator) !*u32 {
    var buf: [4]*Node = undefined;
    var list = std.ArrayList(*Node).initBuffer(&buf);
    list.appendAssumeCapacity(try gpa.create(Node));
    return &list.items[0].base;
}

fn elementOfScratchCopy(gpa: Allocator, names: []const []const u8) ![]const u8 {
    var sfa = std.heap.stackFallback(64, gpa);
    const sorted = try sfa.get().dupe([]const u8, names);
    return sorted[0];
}

const Usage = struct { map: std.StringHashMap(usize), list: std.ArrayList(usize), gpa: Allocator };

fn recordedCounts(usage: *Usage) !void {
    var buf: [64]u8 = undefined;
    var fba = FixedBufferAllocator.init(&buf);
    var list = std.ArrayList(u8).initBuffer(&buf);
    list.clearRetainingCapacity();
    fba.reset();
    try usage.map.put("used", fba.end_index);
    try usage.list.append(usage.gpa, list.capacity);
}

fn chosenAllocation(source: anytype, first: bool) !*u32 {
    const allocator = source.makeAllocator();
    const node = if (first) try allocator.create(Node) else try allocator.create(Node);
    return &node.base;
}

fn nodeInSecondBuffer(scratch: []u8, out: []u8) !*Node {
    var fba = FixedBufferAllocator.init(scratch);
    fba = FixedBufferAllocator.init(out);
    return fba.allocator().create(Node);
}

fn helperThatReassigns(out: []u8) !*Node {
    var scratch: [64]u8 = undefined;
    return nodeInSecondBuffer(&scratch, out);
}

fn elementOfItemsLocal(gpa: Allocator) ![]const u8 {
    var buf: [4][]const u8 = undefined;
    var list = std.ArrayList([]const u8).initBuffer(&buf);
    list.appendAssumeCapacity(try gpa.dupe(u8, "x"));
    const items = list.items;
    return items[0];
}

fn elementOfPartOfItems(gpa: Allocator) ![]const u8 {
    var buf: [4][]const u8 = undefined;
    var list = std.ArrayList([]const u8).initBuffer(&buf);
    list.appendAssumeCapacity(try gpa.dupe(u8, "x"));
    const head = list.items[0..1];
    return head[0];
}

fn partOfElement(gpa: Allocator) ![]const u8 {
    var buf: [4][]const u8 = undefined;
    var list = std.ArrayList([]const u8).initBuffer(&buf);
    list.appendAssumeCapacity(try gpa.dupe(u8, "xy"));
    return list.items[0][1..];
}

fn nodeInDestructuredBuffer(scratch: []u8, out: []u8) !*Node {
    var fba = FixedBufferAllocator.init(scratch);
    var count: usize = 0;
    fba, count = .{ FixedBufferAllocator.init(out), 1 };
    return fba.allocator().create(Node);
}

fn helperThatDestructures(out: []u8) !*Node {
    var scratch: [64]u8 = undefined;
    return nodeInDestructuredBuffer(&scratch, out);
}
