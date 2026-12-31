const std = @import("std");
const posix = std.posix;
const Allocator = std.mem.Allocator;
// zwanzig-disable: unused-decl, swallowed-error, empty-catch-engine

const Node = struct {
    v: usize,
    name: []u8,
};

const Holder = struct {
    b: []u8,

    fn deinit(self: Holder, allocator: Allocator) void {
        allocator.free(self.b);
    }
};

fn split(b: []u8) struct { []u8, []u8 } {
    return .{ b[0..1], b[1..] };
}

fn count(node: *const Node) usize {
    return node.v;
}

fn descriptorOfSystemCall() !void {
    const fd = try posix.open("a", .{}, 0);
    try posix.ftruncate(fd, 0);
}

fn resultOfSystemCall() !i64 {
    const fd = try posix.open("a", .{}, 0);
    const stat = try posix.fstat(fd);
    return stat.size;
}

fn partPassedBeforePendingFree(allocator: Allocator, x: anytype) !void {
    const s = try allocator.alloc(u8, 4);
    defer allocator.free(s);
    x.run(s.ptr);
    allocator.free(s);
}

fn atomicAccess(allocator: Allocator) !u32 {
    const n = try allocator.create(u32);
    @atomicStore(u32, n, 1, .release);
    return @atomicLoad(u32, n, .acquire);
}

fn partsOfBuffer(allocator: Allocator) !usize {
    const s = try allocator.alloc(u8, 4);
    const a, const b = split(s);
    return a.len + b.len;
}

fn getter(allocator: Allocator) !usize {
    const node = try allocator.create(Node);
    node.v = 1;
    return count(node);
}

fn newNamesOfReaders(allocator: Allocator) !?usize {
    const b = try allocator.alloc(u8, 4);
    if (!std.unicode.utf8ValidateSlice(b)) return null;
    return std.mem.findScalar(u8, b, 'a');
}

fn addressAsNumber(allocator: Allocator) !bool {
    const p = try allocator.create(u64);
    return std.mem.isAligned(@intFromPtr(p), 8);
}

fn returnedToNobody(allocator: Allocator) !void {
    const s = try allocator.alloc(u8, 4);
    _ = split(s);
}

fn conditionalViewBeforePendingFree(allocator: Allocator, r: anytype) !void {
    const p = try allocator.alloc(u8, 9);
    defer allocator.free(p);
    const line = std.fmt.bufPrint(p, "a", .{}) catch p;
    r.show(line);
    allocator.free(p);
}

// CONFIG: {"use_widening": false}
// EXPECT: line=28 rule=store-violations-engine severity=error message=resource leak
// EXPECT: line=33 rule=store-violations-engine severity=error message=resource leak
// EXPECT: line=42 rule=store-violations-engine severity=error message=double-free
// EXPECT: line=46 rule=store-violations-engine severity=error message=resource leak
// EXPECT: line=52 rule=store-violations-engine severity=error message=resource leak
// EXPECT: line=58 rule=store-violations-engine severity=error message=resource leak
// EXPECT: line=64 rule=store-violations-engine severity=error message=resource leak
// EXPECT: line=70 rule=store-violations-engine severity=error message=resource leak
// EXPECT: line=75 rule=store-violations-engine severity=error message=resource leak
// EXPECT: line=84 rule=store-violations-engine severity=error message=double-free
