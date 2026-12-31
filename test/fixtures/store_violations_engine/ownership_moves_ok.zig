const std = @import("std");
const Allocator = std.mem.Allocator;
// zwanzig-disable: unused-decl, swallowed-error, empty-catch-engine

const Node = struct {
    name: []u8,
    words: Words,
    n: usize,
    next: ?*Node,

    fn deinit(self: *Node, allocator: Allocator) void {
        allocator.free(self.name);
    }

    fn len(self: *const Node) usize {
        return self.name.len;
    }
};

const Words = struct { words: []u8 };

var kept: ?[]u8 = null;

fn returnedThroughCast(allocator: Allocator) !*anyopaque {
    const p = try allocator.create(u64);
    return @ptrCast(p);
}

fn returnedFromBranches(allocator: Allocator, c: bool) !?*anyopaque {
    const p = try allocator.create(u64);
    return if (c) @ptrCast(p) else @ptrCast(@alignCast(p));
}

fn returnedByStdView(allocator: Allocator, s: []const u8) ![]u8 {
    const r = try allocator.alloc(u8, s.len);
    return std.ascii.lowerString(r, s);
}

fn returnedByFunction(allocator: Allocator, s: []const u8) ![]u8 {
    const r = try allocator.alloc(u8, s.len);
    return lower(r, s);
}

fn reallocated(allocator: Allocator, n: usize) ![]u8 {
    const r = try allocator.alloc(u8, 9);
    return try allocator.realloc(r, n);
}

fn returnedInNestedLiteral(allocator: Allocator) !Node {
    const r = try allocator.alloc(u8, 9);
    return .{ .name = &.{}, .words = .{ .words = r }, .n = 0, .next = null };
}

fn storedInGlobal(allocator: Allocator) !void {
    kept = try allocator.alloc(u8, 9);
}

fn sliceStoredInGlobal(allocator: Allocator) !void {
    const r = try allocator.alloc(u8, 9);
    kept = r[0..2];
}

fn freedByFunction(allocator: Allocator) !void {
    const r = try allocator.alloc(u8, 9);
    freeIt(allocator, r);
}

fn freedByDeferredFunction(allocator: Allocator) !void {
    const r = try allocator.alloc(u8, 9);
    defer freeIt(allocator, r);
}

fn ownedByStructWithDeinit(allocator: Allocator) !void {
    var node: Node = .{ .name = try allocator.alloc(u8, 3), .words = undefined, .n = 0, .next = null };
    node.deinit(allocator);
}

fn ownedByStructWithDeferredDeinit(allocator: Allocator) !void {
    const r = try allocator.alloc(u8, 9);
    var node: Node = .{ .name = r, .words = undefined, .n = 0, .next = null };
    defer node.deinit(allocator);
}

fn givenToUnknownMethod(allocator: Allocator, x: anytype) !void {
    const r = try allocator.create(Node);
    x.submit(r) catch allocator.destroy(r);
}

fn givenToThread(allocator: Allocator) !void {
    const r = try allocator.create(Node);
    _ = std.c.pthread_create(undefined, null, undefined, @ptrCast(r));
}

fn returnedFromBlock(allocator: Allocator, c: u8) ![]u8 {
    const r = try allocator.alloc(u8, 9);
    return switch (c) {
        0 => r,
        else => blk: {
            break :blk r[1..];
        },
    };
}

fn chosenResource(allocator: Allocator, c: bool) !void {
    const p = try allocator.alloc(u8, 9);
    const q = try allocator.alloc(u8, 9);
    const x = if (c) p else q;
    const y = if (c) q else p;
    allocator.free(x);
    allocator.free(y);
}

fn appendedThroughCast(allocator: Allocator, list: *std.ArrayList([]u8)) !void {
    const p = try allocator.alloc(u8, 9);
    try list.append(allocator, @constCast(p));
}
pub fn returnedInContainer(allocator: Allocator) !std.ArrayList(u8) {
    const p = try allocator.alloc(u8, 9);
    return std.ArrayList(u8).fromOwnedSlice(p);
}

fn ownedByLocalContainer(allocator: Allocator) !void {
    const p = try allocator.alloc(u8, 9);
    var l = std.ArrayList(u8).fromOwnedSlice(p);
    defer l.deinit(allocator);
}

fn returnedParent(allocator: Allocator) !*u8 {
    const r = try allocator.create(Node);
    r.n = 1;
    return @fieldParentPtr("n", &r.n);
}

fn returnedCastedLocal(allocator: Allocator) !*Node {
    const r = try allocator.create(Node);
    const b: *Node = @ptrCast(@alignCast(r));
    return b;
}

fn storedInPointee(allocator: Allocator, out: *[]u8) !void {
    const r = try allocator.alloc(u8, 9);
    out.* = r;
}

fn givenToSpawn(allocator: Allocator) !void {
    const r = try allocator.alloc(u8, 9);
    const t = try std.Thread.spawn(.{}, freeIt, .{ allocator, r });
    t.join();
}

fn returnedDescriptor() !std.posix.fd_t {
    const fd = try std.posix.open("a", .{}, 0);
    return @intCast(fd);
}

fn lower(r: []u8, s: []const u8) []u8 {
    @memcpy(r, s);
    return r;
}

fn freeIt(a: Allocator, b: []u8) void {
    a.free(b);
}

const testing = std.testing;

test "callback" {
    const S = struct {
        var last: ?[]u8 = null;

        fn deinit() void {
            if (last) |d| testing.allocator.free(d);
            last = null;
        }

        fn write(data: []const u8) void {
            if (last) |d| testing.allocator.free(d);
            last = testing.allocator.dupe(u8, data) catch @panic("OOM");
        }
    };
    defer S.deinit();
    S.write("a");
    S.write("b");
    try testing.expectEqualStrings("b", S.last.?);
}

fn movedPointerArithmetic(self: *Reverse, new_capacity: usize) !void {
    const new_memory = try self.allocator.alloc(u8, new_capacity);
    self.data.ptr = new_memory.ptr + new_capacity - self.data.len;
}

const Reverse = struct { data: []u8, allocator: Allocator };

const Server = struct { arena: Allocator };

fn returnedView(allocator: Allocator) !Server {
    const arena = try allocator.create(std.heap.ArenaAllocator);
    errdefer allocator.destroy(arena);
    arena.* = std.heap.ArenaAllocator.init(allocator);
    return .{ .arena = arena.allocator() };
}

fn optionalDirectory(io: std.Io) void {
    var dir_opt = std.Io.Dir.cwd().openDir(io, "a", .{}) catch null;
    if (dir_opt) |*dir| {
        defer dir.close(io);
    }
}

fn optionalComparedWithNull(allocator: Allocator) u8 {
    const buf: ?[]u8 = allocator.alloc(u8, 4) catch null;
    if (buf == null) return 0;
    allocator.free(buf.?);
    return 1;
}

fn caughtError(allocator: Allocator, r: *std.Io.Reader) ![]u8 {
    const buf = try allocator.alloc(u8, 4);
    errdefer allocator.free(buf);
    r.readSliceAll(buf) catch |err| switch (err) {
        error.EndOfStream => return error.Short,
        else => |e| return e,
    };
    if (r.takeByte()) |_| {} else |err| return err;
    return buf;
}

// CONFIG: {"use_widening": false}
// EXPECT: none
