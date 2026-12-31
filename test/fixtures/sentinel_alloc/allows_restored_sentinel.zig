// Correct code: the sentinel comes back before the memory is freed, the slice that is freed
// is another one, or the free does not run.
// EXPECT: none
const std = @import("std");

const View = struct { s: []const u8 };

pub fn conditionalFree(gpa: std.mem.Allocator, z_owned: bool) !void {
    const z = try gpa.dupeZ(u8, "abc");
    defer gpa.free(z);
    freeIfOwned(gpa, z, z_owned);
    freeUnlessEmpty(gpa, z);
}

fn freeIfOwned(gpa: std.mem.Allocator, s: []const u8, owned: bool) void {
    if (owned) gpa.free(s);
}

fn freeUnlessEmpty(gpa: std.mem.Allocator, s: []const u8) void {
    if (s.len > 0) return;
    gpa.free(s);
}

pub fn typedArenaAllocator(gpa: std.mem.Allocator) !void {
    var state = std.heap.ArenaAllocator.init(gpa);
    defer state.deinit();
    const a: std.mem.Allocator = state.allocator();
    const s: []const u8 = try a.dupeZ(u8, "abc");
    std.debug.print("{s}\n", .{s});
}

pub fn replacedThroughPointer(gpa: std.mem.Allocator) !void {
    const z = try gpa.dupeZ(u8, "abc");
    var v: []const u8 = z;
    try replace(gpa, &v);
    gpa.free(v);
    gpa.free(z);
}

fn replace(gpa: std.mem.Allocator, v: *[]const u8) !void {
    v.* = try gpa.dupe(u8, "other");
}

pub fn longerSlice(gpa: std.mem.Allocator) !void {
    const z = try gpa.dupeZ(u8, "abc");
    var raw: []u8 = z;
    raw.len += 1;
    gpa.free(raw);
}

pub fn restoredOnReturn(gpa: std.mem.Allocator, n: usize) ![:0]u8 {
    const buf: []u8 = try gpa.allocSentinel(u8, n, 0);
    @memset(buf, 'a');
    return buf.ptr[0..n :0];
}

pub fn restoredOnFree(gpa: std.mem.Allocator, given: ?[]const u8) !void {
    const s = given orelse try gpa.dupeZ(u8, "abc");
    defer if (given == null) gpa.free(s.ptr[0..s.len :0]);
    std.debug.print("{s}\n", .{s});
}

pub fn absorbed(gpa: std.mem.Allocator) !void {
    const z = try gpa.dupeZ(u8, "abc");
    defer gpa.free(std.mem.absorbSentinel(z));
    const v: View = .{ .s = z };
    std.debug.print("{s}\n", .{v.s});
}

pub fn freedByThread(gpa: std.mem.Allocator, view: *View) !void {
    const z = try gpa.dupeZ(u8, "abc");
    view.s = z;
    const thread = try std.Thread.spawn(.{}, freeZ, .{ gpa, z });
    thread.join();
}

fn freeZ(gpa: std.mem.Allocator, z: [:0]u8) void {
    gpa.free(z);
}

pub fn freedWithSentinel(gpa: std.mem.Allocator, view: *View) !void {
    const z = try gpa.dupeZ(u8, "abc");
    view.s = z;
    freeZ(gpa, z);
}

inline fn inlineChoice(gpa: std.mem.Allocator, zero: bool, other: []u8) !void {
    const s = if (zero) try gpa.dupeZ(u8, "abc") else other;
    gpa.free(s);
}

pub fn loopChoice(gpa: std.mem.Allocator, comptime zero: bool, other: []u8) !void {
    const s = blk: {
        while (!zero) break :blk other;
        break :blk try gpa.dupeZ(u8, "abc");
    };
    gpa.free(s);
}

const my_fmt = struct {
    fn allocPrintSentinel(gpa: std.mem.Allocator, text: []const u8, sentinel: ?u8) ![]u8 {
        _ = sentinel;
        return gpa.dupe(u8, text);
    }
};

pub fn otherFunction(gpa: std.mem.Allocator) ![]u8 {
    return my_fmt.allocPrintSentinel(gpa, "abc", null);
}

extern fn keepPath(path: [*:0]const u8) void;

pub fn keptByC(gpa: std.mem.Allocator, view: *View) !void {
    const z = try gpa.dupeZ(u8, "abc");
    keepPath(z.ptr);
    view.s = z;
}

pub fn replacedAllocator(gpa: std.mem.Allocator) !void {
    var state = std.heap.ArenaAllocator.init(gpa);
    defer state.deinit();
    var a = gpa;
    a = state.allocator();
    const s: []const u8 = try a.dupeZ(u8, "abc");
    std.debug.print("{s}\n", .{s});
}
