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

fn returnOfLength(allocator: Allocator) !usize {
    const buf = try allocator.alloc(u8, 4);
    return buf.len;
}

fn returnOfElement(allocator: Allocator) !u8 {
    const buf = try allocator.alloc(u8, 4);
    return buf[0];
}

fn comparison(allocator: Allocator) !bool {
    const buf = try allocator.alloc(u8, 4);
    return std.mem.eql(u8, buf, "a");
}

fn filledAndPrinted(allocator: Allocator, r: *std.Io.Reader) !void {
    const buf = try allocator.alloc(u8, 4);
    try r.readSliceAll(buf);
    std.debug.print("{s}", .{buf});
}

fn readByFunctions(allocator: Allocator) !usize {
    const buf = try allocator.alloc(u8, 4);
    fill(buf);
    return count(buf);
}

fn leakOnOneReturn(allocator: Allocator, c: bool) !?[]u8 {
    const buf = try allocator.alloc(u8, 4);
    if (c) return null;
    return buf;
}

fn structWithoutDeinit(allocator: Allocator) !void {
    const r = try allocator.alloc(u8, 9);
    const node: Node = .{ .name = r, .words = undefined, .n = 0, .next = null };
    std.debug.print("{d}", .{node.len()});
}

fn returnOfField(allocator: Allocator) !usize {
    const r = try allocator.create(Node);
    r.n = 3;
    return r.n;
}

fn fileSize(io: std.Io, dir: std.Io.Dir) !u64 {
    const f = try dir.openFile(io, "a", .{});
    const s = try f.stat(io);
    return s.size;
}

fn copiedIntoList(allocator: Allocator, out: *std.ArrayList(u8)) !void {
    const buf = try allocator.alloc(u8, 4);
    try out.appendSlice(allocator, buf);
}

fn filledByBuiltin(allocator: Allocator) !void {
    const buf = try allocator.alloc(u8, 4);
    @memset(buf, 0);
}

fn fill(b: []u8) void {
    for (b) |*x| x.* = 1;
}

fn count(b: []const u8) usize {
    var n: usize = 0;
    for (b) |x| n += x;
    return n;
}

// CONFIG: {"use_widening": false}
// EXPECT: line=23 rule=store-violations-engine severity=error message=resource leak
// EXPECT: line=28 rule=store-violations-engine severity=error message=resource leak
// EXPECT: line=33 rule=store-violations-engine severity=error message=resource leak
// EXPECT: line=38 rule=store-violations-engine severity=error message=resource leak
// EXPECT: line=44 rule=store-violations-engine severity=error message=resource leak
// EXPECT: line=50 rule=store-violations-engine severity=error message=resource leak
// EXPECT: line=56 rule=store-violations-engine severity=error message=resource leak
// EXPECT: line=62 rule=store-violations-engine severity=error message=resource leak
// EXPECT: line=68 rule=store-violations-engine severity=error message=resource leak
// EXPECT: line=74 rule=store-violations-engine severity=error message=resource leak
// EXPECT: line=79 rule=store-violations-engine severity=error message=resource leak
