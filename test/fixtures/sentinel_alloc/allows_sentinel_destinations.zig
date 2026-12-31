// The sentinel stays, or zwanzig does not know the destination, or nothing frees or keeps
// the plain slice.
// EXPECT: none
const std = @import("std");

const Bytes = []u8;
const Entry = struct { name: []const u8, path: ?[:0]const u8 = null };

const Private = struct { title: ?[:0]const u8 = null };

pub fn setTitle(priv: *Private, gpa: std.mem.Allocator, title: []const u8) !void {
    priv.title = try gpa.dupeZ(u8, title);
}

pub fn sentinelArray(gpa: std.mem.Allocator, args: []const []const u8) !void {
    const buf = try gpa.allocSentinel(?[*:0]const u8, args.len, null);
    for (args, 0..) |arg, i| buf[i] = try gpa.dupeZ(u8, arg);
    use(buf.ptr);
}

pub fn path(gpa: std.mem.Allocator, linux: bool) !void {
    const target: [:0]const u8 = switch (linux) {
        true => try gpa.dupeZ(u8, "/proc"),
        false => try gpa.dupeZ(u8, "/tmp"),
    };
    defer gpa.free(target);
}

extern fn use(p: [*:null]const ?[*:0]const u8) void;

pub fn subSlice(gpa: std.mem.Allocator) !void {
    const s = try gpa.dupeZ(u8, "abc");
    const head = s[0..1];
    gpa.free(s);
    _ = head;
}

pub fn borrowed(gpa: std.mem.Allocator) !void {
    const s = try gpa.dupeZ(u8, "a");
    defer gpa.free(s);
    print(s);
    var list: std.ArrayList([:0]u8) = .empty;
    try list.append(gpa, s);
}

fn print(text: []const u8) void {
    std.debug.print("{s}\n", .{text});
}

pub fn comptimeChoice(gpa: std.mem.Allocator, comptime T: type, comptime zero: bool) !T {
    const r = if (zero) try gpa.allocSentinel(u8, 3, 0) else try gpa.alloc(u8, 3);
    @memcpy(r, "abc");
    return r;
}

pub fn filled(gpa: std.mem.Allocator) !void {
    const buf = try gpa.allocSentinel(u8, 3, 0);
    defer gpa.free(buf);
    _ = fill(buf);
}

fn fill(out: []u8) []u8 {
    @memset(out, 'a');
    return out;
}
