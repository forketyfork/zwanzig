// Memory of an allocator over a local buffer, and an allocator that points to a local.
const std = @import("std");
const Allocator = std.mem.Allocator;
const FixedBufferAllocator = std.heap.FixedBufferAllocator;
const Node = struct { base: u32 };

fn byValue() FixedBufferAllocator {
    var buf: [64]u8 = undefined;
    const fba = FixedBufferAllocator.init(&buf);
    return fba;
}

fn byValueDeclLiteral() FixedBufferAllocator {
    var buf: [64]u8 = undefined;
    return .init(&buf);
}

fn arenaOverLocal() !*Node {
    var buf: [64]u8 = undefined;
    var fba = FixedBufferAllocator.init(&buf);
    var arena = std.heap.ArenaAllocator.init(fba.allocator());
    return arena.allocator().create(Node);
}

fn arenaItself() std.heap.ArenaAllocator {
    var buf: [64]u8 = undefined;
    var fba = FixedBufferAllocator.init(&buf);
    return std.heap.ArenaAllocator.init(fba.allocator());
}

fn reassigned(backing: []u8) !*Node {
    var buf: [64]u8 = undefined;
    var fba = FixedBufferAllocator.init(backing);
    fba = FixedBufferAllocator.init(&buf);
    return fba.allocator().create(Node);
}

fn reassignedDeclLiteral(backing: []u8, small: bool) !*Node {
    var buf: [64]u8 = undefined;
    var fba: FixedBufferAllocator = .init(backing);
    if (small) fba = .init(&buf);
    const allocator = fba.allocator();
    return allocator.create(Node);
}

fn fallback(gpa: Allocator) ![]u8 {
    var sfa = std.heap.stackFallback(64, gpa);
    const allocator = sfa.get();
    return allocator.alloc(u8, 8);
}

fn allocatorOfLocalArena(gpa: Allocator) Allocator {
    var arena = std.heap.ArenaAllocator.init(gpa);
    return arena.allocator();
}

fn allocatorOfLocalFallback(gpa: Allocator) Allocator {
    var sfa = std.heap.stackFallback(64, gpa);
    return sfa.get();
}

const Builder = struct { arena: std.heap.ArenaAllocator, gpa: Allocator };

fn allocatorBesideItsArena(gpa: Allocator) Builder {
    var arena = std.heap.ArenaAllocator.init(gpa);
    const a = arena.allocator();
    return .{ .arena = arena, .gpa = a };
}

const Context = struct {
    gpa: Allocator,
    count: usize = 0,

    fn node(self: *Context) !*Node {
        self.count += 1;
        const result = try self.gpa.create(Node);
        result.base = 0;
        return result;
    }
};

fn allocatorInField() !*Node {
    var buf: [64]u8 = undefined;
    var fba = FixedBufferAllocator.init(&buf);
    const context: Context = .{ .gpa = fba.allocator() };
    return context.gpa.create(Node);
}

fn allocatorInFieldOfReceiver() !*Node {
    var buf: [64]u8 = undefined;
    var fba = FixedBufferAllocator.init(&buf);
    var context: Context = .{ .gpa = fba.allocator() };
    return context.node();
}

fn makeNode(gpa: Allocator) !*Node {
    return gpa.create(Node);
}

fn allocatorArgument() !*Node {
    var buf: [64]u8 = undefined;
    var fba = FixedBufferAllocator.init(&buf);
    return makeNode(fba.allocator());
}

fn over(buffer: []u8) FixedBufferAllocator {
    return FixedBufferAllocator.init(buffer);
}

fn allocatorFromHelper() !*Node {
    var buf: [64]u8 = undefined;
    var fba = over(&buf);
    return fba.allocator().create(Node);
}

fn nodeInArenaOver(gpa: Allocator) !*Node {
    var arena = std.heap.ArenaAllocator.init(gpa);
    return arena.allocator().create(Node);
}

fn arenaInHelper() !*Node {
    var buf: [64]u8 = undefined;
    var fba = FixedBufferAllocator.init(&buf);
    return nodeInArenaOver(fba.allocator());
}

fn chosenAllocator(gpa: Allocator, small: bool) !*Node {
    var buf: [64]u8 = undefined;
    var fba = FixedBufferAllocator.init(&buf);
    const allocator = if (small) fba.allocator() else gpa;
    return allocator.create(Node);
}

fn formatted(n: u32) ![]u8 {
    var buf: [64]u8 = undefined;
    var fba = FixedBufferAllocator.init(&buf);
    return std.fmt.allocPrint(fba.allocator(), "{d}", .{n});
}

fn listOverBuffer() std.ArrayList(u8) {
    var buf: [64]u8 = undefined;
    var list = std.ArrayList(u8).initBuffer(&buf);
    list.appendAssumeCapacity(1);
    return list;
}

fn itemsOverBuffer() []u8 {
    var buf: [64]u8 = undefined;
    var list: std.ArrayList(u8) = .initBuffer(&buf);
    list.appendAssumeCapacity(1);
    return list.items;
}

fn itemsOfGrownList() ![]u8 {
    var buf: [64]u8 = undefined;
    var fba = FixedBufferAllocator.init(&buf);
    var list: std.ArrayList(u8) = .empty;
    try list.appendSlice(fba.allocator(), "abc");
    return list.items;
}

fn ownedSliceOfList(gpa: Allocator) ![]u8 {
    var buf: [64]u8 = undefined;
    var fba = FixedBufferAllocator.init(&buf);
    var list: std.ArrayList(u8) = .empty;
    try list.appendSlice(gpa, "abc");
    return list.toOwnedSlice(fba.allocator());
}

fn managedListOfLocalArena(gpa: Allocator) std.array_list.Managed(u8) {
    var arena = std.heap.ArenaAllocator.init(gpa);
    return std.array_list.Managed(u8).init(arena.allocator());
}

fn mapWithLocalAllocator(gpa: Allocator) std.AutoHashMap(u32, u32) {
    var arena = std.heap.ArenaAllocator.init(gpa);
    const map = std.AutoHashMap(u32, u32).init(arena.allocator());
    return map;
}

fn storedAllocator(context: *Context, gpa: Allocator) void {
    var arena = std.heap.ArenaAllocator.init(gpa);
    context.gpa = arena.allocator();
}

fn behindPointer() !*Node {
    var buf: [64]u8 = undefined;
    var fba = FixedBufferAllocator.init(&buf);
    const p = &fba;
    return p.allocator().create(Node);
}

fn nodeFrom(fba: *FixedBufferAllocator) !*Node {
    return fba.allocator().create(Node);
}

fn pointerArgument() !*Node {
    var buf: [64]u8 = undefined;
    var fba = FixedBufferAllocator.init(&buf);
    return nodeFrom(&fba);
}

fn secondReferenceToArena() !*Node {
    var buf: [64]u8 = undefined;
    var fba = FixedBufferAllocator.init(&buf);
    var state: std.heap.ArenaAllocator.State = .init;
    var arena = state.promote(fba.allocator());
    return arena.allocator().create(Node);
}

const FontConfig = struct {
    arena: std.heap.ArenaAllocator,
    name: []const u8,

    fn init(gpa: Allocator, name: []const u8) !FontConfig {
        var arena = std.heap.ArenaAllocator.init(gpa);
        errdefer arena.deinit();
        return .{ .name = try arena.allocator().dupe(u8, name), .arena = arena };
    }
};

const SurfaceConfig = struct { arena: std.heap.ArenaAllocator, font: FontConfig };

fn nestedArenaKeepsChildAllocator(gpa: Allocator) !SurfaceConfig {
    var arena = std.heap.ArenaAllocator.init(gpa);
    errdefer arena.deinit();
    const allocator = arena.allocator();
    return .{ .font = try FontConfig.init(allocator, "mono"), .arena = arena };
}

fn elementMemoryIsNotTheList(names: []const []const u8) ![][]const u8 {
    var buf: [4][]const u8 = undefined;
    var list = std.ArrayList([]const u8).initBuffer(&buf);
    list.appendAssumeCapacity(names[0]);
    return list.items[0..1];
}

fn chosenBuffer(first: bool) !*u32 {
    var buf: [64]u8 = undefined;
    var fba = FixedBufferAllocator.init(&buf);
    const allocator = fba.allocator();
    const node = if (first) try allocator.create(Node) else try allocator.create(Node);
    return &node.base;
}

fn bufferFirst(gpa: Allocator) !*Node {
    var buf: [64]u8 = undefined;
    var first = std.heap.BufferFirstAllocator.init(&buf, gpa);
    return first.allocator().create(Node);
}

fn writerWithLocalArena(gpa: Allocator) std.Io.Writer.Allocating {
    var arena = std.heap.ArenaAllocator.init(gpa);
    return std.Io.Writer.Allocating.init(arena.allocator());
}

fn managedCopy(gpa: Allocator, source: *std.ArrayList(u8)) std.array_list.Managed(u8) {
    var arena = std.heap.ArenaAllocator.init(gpa);
    return source.toManaged(arena.allocator());
}

fn clonedList(source: *std.ArrayList(u8)) !std.ArrayList(u8) {
    var buf: [64]u8 = undefined;
    var fba = FixedBufferAllocator.init(&buf);
    return source.clone(fba.allocator());
}

fn regrown() ![]u8 {
    var buf: [64]u8 = undefined;
    var fba = FixedBufferAllocator.init(&buf);
    const allocator = fba.allocator();
    const small = try allocator.alloc(u8, 1);
    return allocator.realloc(small, 2);
}

const Nodes = struct { nodes: []Node, items: []*const u32, names: []const []const u8 };

fn addressInSliceField() *u32 {
    var storage: [2]Node = undefined;
    var holder: Nodes = undefined;
    holder.nodes = &storage;
    return &holder.nodes[0].base;
}

fn elementOfLiteralInField() []const u8 {
    var buf: [8]u8 = undefined;
    const holder: Nodes = .{ .nodes = &.{}, .items = &.{}, .names = &.{&buf} };
    return holder.names[0];
}

fn elementOfSlicedArray(n: u32) *const u32 {
    var x = n;
    x += 1;
    var pointers = [_]*const u32{&x};
    var holder: Nodes = undefined;
    holder.items = pointers[0..];
    return holder.items[0];
}

const Named = struct { base: u32, name: []const u8 };
const NamedHolder = struct { named: *const Named };

fn fieldOfPointerField() []const u8 {
    var buf: [8]u8 = undefined;
    var named: Named = .{ .base = 1, .name = "" };
    named.name = &buf;
    var holder: NamedHolder = undefined;
    holder.named = &named;
    return holder.named.name;
}

fn elementFromSameBuffer() ![]const u8 {
    var buf: [64]u8 = undefined;
    var fba = FixedBufferAllocator.init(&buf);
    const allocator = fba.allocator();
    const names = try allocator.alloc([]const u8, 2);
    names[0] = try allocator.dupe(u8, "x");
    return names[0];
}

fn overWithReset(buffer: []u8) !*Node {
    var fba = FixedBufferAllocator.init(buffer);
    fba.end_index = 0;
    return fba.allocator().create(Node);
}

fn helperWithReset() !*Node {
    var buf: [64]u8 = undefined;
    return overWithReset(&buf);
}

// EXPECT: line=10 rule=stack-escape-engine severity=error
// EXPECT: line=15 rule=stack-escape-engine severity=error
// EXPECT: line=22 rule=stack-escape-engine severity=error
// EXPECT: line=28 rule=stack-escape-engine severity=error
// EXPECT: line=35 rule=stack-escape-engine severity=error
// EXPECT: line=43 rule=stack-escape-engine severity=error
// EXPECT: line=49 rule=stack-escape-engine severity=error
// EXPECT: line=54 rule=stack-escape-engine severity=error
// EXPECT: line=59 rule=stack-escape-engine severity=error
// EXPECT: line=67 rule=stack-escape-engine severity=error
// EXPECT: line=86 rule=stack-escape-engine severity=error
// EXPECT: line=93 rule=stack-escape-engine severity=error
// EXPECT: line=103 rule=stack-escape-engine severity=error
// EXPECT: line=113 rule=stack-escape-engine severity=error
// EXPECT: line=124 rule=stack-escape-engine severity=error
// EXPECT: line=131 rule=stack-escape-engine severity=error
// EXPECT: line=137 rule=stack-escape-engine severity=error
// EXPECT: line=144 rule=stack-escape-engine severity=error
// EXPECT: line=151 rule=stack-escape-engine severity=error
// EXPECT: line=159 rule=stack-escape-engine severity=error
// EXPECT: line=167 rule=stack-escape-engine severity=error
// EXPECT: line=172 rule=stack-escape-engine severity=error
// EXPECT: line=178 rule=stack-escape-engine severity=error
// EXPECT: line=183 rule=stack-escape-engine severity=error
// EXPECT: line=190 rule=stack-escape-engine severity=error
// EXPECT: line=200 rule=stack-escape-engine severity=error
// EXPECT: line=208 rule=stack-escape-engine severity=error
// EXPECT: line=228 rule=stack-escape-engine severity=error
// EXPECT: line=235 rule=stack-escape-engine severity=error
// EXPECT: line=243 rule=stack-escape-engine severity=error
// EXPECT: line=249 rule=stack-escape-engine severity=error
// EXPECT: line=254 rule=stack-escape-engine severity=error
// EXPECT: line=259 rule=stack-escape-engine severity=error
// EXPECT: line=265 rule=stack-escape-engine severity=error
// EXPECT: line=273 rule=stack-escape-engine severity=error
// EXPECT: line=282 rule=stack-escape-engine severity=error
// EXPECT: line=288 rule=stack-escape-engine severity=error
// EXPECT: line=297 rule=stack-escape-engine severity=error
// EXPECT: line=309 rule=stack-escape-engine severity=error
// EXPECT: line=318 rule=stack-escape-engine severity=error
// EXPECT: line=329 rule=stack-escape-engine severity=error
