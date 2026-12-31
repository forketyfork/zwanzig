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

const Text = struct { text: []const u8 };

fn unknownCallBetweenDeferAndFree(allocator: Allocator, x: anytype) !void {
    const s = try allocator.alloc(u8, 4);
    defer allocator.free(s);
    x.run(s);
    allocator.free(s);
}

fn unknownCallBeforeAppend(allocator: Allocator, x: anytype, out: *std.ArrayList(Text)) !void {
    if (x.ok()) {
        const s = try allocator.alloc(u8, 4);
        defer allocator.free(s);
        x.measure(s);
        try out.append(allocator, .{ .text = s });
    }
}

fn indexOfElement(allocator: Allocator) !usize {
    const buf = try allocator.alloc(u8, 4);
    const n = std.mem.indexOfScalar(u8, buf, 'a') orelse 0;
    return n;
}

fn elementFromBlock(allocator: Allocator) !u8 {
    const buf = try allocator.alloc(u8, 4);
    const v = blk: {
        const w = buf[0];
        break :blk w;
    };
    return v;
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
// EXPECT: line=97 rule=store-violations-engine severity=error message=double-free
// EXPECT: line=107 rule=store-violations-engine severity=error message=resource is freed by defer but already escaped into an outer container — use-after-free
// EXPECT: line=112 rule=store-violations-engine severity=error message=resource leak
// EXPECT: line=118 rule=store-violations-engine severity=error message=resource leak
