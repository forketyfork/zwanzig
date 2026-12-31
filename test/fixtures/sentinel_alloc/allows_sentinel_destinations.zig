// The holder with the sentinel is freed or kept, the memory is of an arena, or zwanzig does
// not know what happens to the allocation.
// EXPECT: none
const std = @import("std");

const Parser = struct {
    src: []const u8,

    fn init(src: []const u8) Parser {
        return .{ .src = src };
    }
};

const Pool = struct {
    fn free(_: *Pool, _: []const u8) void {}
};

pub fn view(gpa: std.mem.Allocator) !void {
    const z = try gpa.dupeZ(u8, "abc");
    defer gpa.free(z);
    const v: []const u8 = z;
    std.debug.print("{s}\n", .{v});
}

pub fn arrayOfViews(gpa: std.mem.Allocator) !void {
    const z = try gpa.dupeZ(u8, "abc");
    defer gpa.free(z);
    const argv = [_][]const u8{ "cc", z };
    std.debug.print("{d}\n", .{argv.len});
}

pub fn fieldView(gpa: std.mem.Allocator) !void {
    const z = try gpa.dupeZ(u8, "abc");
    defer gpa.free(z);
    var p: Parser = .{ .src = z };
    p.src = z[0..1];
    var q = Parser.init(z);
    q.src = "";
}

pub fn copiedInCallee(gpa: std.mem.Allocator) !void {
    const z = try gpa.dupeZ(u8, "abc");
    defer gpa.free(z);
    skip(z);
    pick(null, z);
}

fn skip(text: []const u8) void {
    var rest: []const u8 = text;
    while (rest.len > 0) rest = rest[1..];
}

fn pick(alt: ?[]const u8, text: []const u8) void {
    const t = alt orelse text;
    std.debug.print("{s}\n", .{t});
}

pub fn merged(gpa: std.mem.Allocator, alt: ?[]const u8) !void {
    const z = try gpa.dupeZ(u8, "abc");
    defer gpa.free(z);
    const t = alt orelse z;
    std.debug.print("{s}\n", .{t});
}

pub fn listOfViews(gpa: std.mem.Allocator) !void {
    const z = try gpa.dupeZ(u8, "abc");
    defer gpa.free(z);
    var list: std.ArrayList([]const u8) = .empty;
    defer list.deinit(gpa);
    try list.append(gpa, z);
}

pub fn otherFree(gpa: std.mem.Allocator, pool: *Pool) !void {
    const z = try gpa.dupeZ(u8, "abc");
    defer gpa.free(z);
    pool.free(z[0..1]);
}

pub fn wholeAllocation(gpa: std.mem.Allocator) !void {
    const z = try gpa.dupeZ(u8, "abc");
    gpa.free(z[0 .. z.len + 1]);
}

pub fn castArgument(gpa: std.mem.Allocator) !void {
    const z = try gpa.dupeZ(u8, "abc");
    defer gpa.free(z);
    std.debug.print("{s}\n", .{@as([]const u8, z)});
}

pub fn arenas(gpa: std.mem.Allocator, arena: std.mem.Allocator) ![]const u8 {
    var state = std.heap.ArenaAllocator.init(gpa);
    defer state.deinit();
    const s: []const u8 = try state.allocator().dupeZ(u8, "abc");
    const a = state.allocator();
    const t: []const u8 = try a.dupeZ(u8, "abc");
    std.debug.print("{s}{s}\n", .{ s, t });
    return arena.dupeZ(u8, "abc");
}

pub fn comptimeChoice(gpa: std.mem.Allocator, comptime zero: bool, other: []u8) !void {
    const s = if (zero) try gpa.dupeZ(u8, "abc") else other;
    gpa.free(s);
}

pub fn freedByHelper(gpa: std.mem.Allocator, holder: *Parser) !void {
    const z = try gpa.dupeZ(u8, "abc");
    holder.src = z;
    freeWithSentinel(gpa, holder.src);
    freeWithSentinel(gpa, z);
}

fn freeWithSentinel(gpa: std.mem.Allocator, content: []const u8) void {
    gpa.free(content.ptr[0 .. content.len + 1]);
}

pub fn keptElsewhere(gpa: std.mem.Allocator, owned: *std.ArrayList([:0]u8), p: *Parser) !void {
    const z = try gpa.dupeZ(u8, "abc");
    try owned.append(gpa, z);
    p.src = z;
}

pub fn otherValueFreed(gpa: std.mem.Allocator) !void {
    var out: []u8 = try gpa.alloc(u8, 1);
    gpa.free(out);
    const z = try gpa.dupeZ(u8, "abc");
    defer gpa.free(z);
    out = z;
    std.debug.print("{s}\n", .{out});
}

pub fn maybeSentinel(gpa: std.mem.Allocator, comptime sentinel: ?u8) ![]u8 {
    const s: []u8 = try gpa.allocWithOptions(u8, 3, null, sentinel);
    return s;
}

pub fn typeInfoChoice(gpa: std.mem.Allocator, comptime T: type) !T {
    switch (@typeInfo(T)) {
        .pointer => |info| {
            const s = if (info.sentinel()) |zero|
                try gpa.allocSentinel(info.child, 3, zero)
            else
                try gpa.alloc(info.child, 3);
            errdefer gpa.free(s);
            return s;
        },
        else => @compileError("not a slice"),
    }
}

pub fn arrayLengthChoice(gpa: std.mem.Allocator, bytes: [4]u8, other: []u8) !void {
    const s = if (bytes.len == 4) try gpa.dupeZ(u8, &bytes) else other;
    gpa.free(s);
}

pub fn oneSideKnown(gpa: std.mem.Allocator, comptime zero: bool, flag: bool, other: []u8) !void {
    const s = blk: {
        if (zero and flag) break :blk try gpa.dupeZ(u8, "abc");
        break :blk other;
    };
    gpa.free(s);
}
