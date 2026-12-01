// EXPECT: none
const std = @import("std");

pub fn open(allocator: std.mem.Allocator, path: []const u8) !void {
    const path_z = try allocator.dupeZ(u8, path);
    defer allocator.free(path_z);
    try openC(path_z);
}

fn openC(path: [:0]const u8) !void {
    _ = path;
}

pub fn count(allocator: std.mem.Allocator) !usize {
    const buf = try allocator.allocSentinel(u8, 16, 0);
    defer allocator.free(buf);
    @memset(buf, 'a');
    var n: usize = 0;
    for (buf) |c| {
        if (c == 'a') n += 1;
    }
    return n + buf.len;
}

pub fn show(allocator: std.mem.Allocator) !void {
    const msg = try allocator.dupeZ(u8, "hi");
    defer allocator.free(msg);
    std.debug.print("{s} {d}\n", .{ msg, msg.len });
    const same = std.mem.eql(u8, msg, "hi");
    _ = same;
}

fn takesAligned(path: [:0]align(1) u8) void {
    _ = path;
}

pub fn aligned(allocator: std.mem.Allocator) !void {
    const path_z = try allocator.dupeZ(u8, "p");
    defer allocator.free(path_z);
    takesAligned(path_z);
}

pub fn handledCatch(allocator: std.mem.Allocator) !usize {
    const a = allocator.dupeZ(u8, "a") catch return 0;
    defer allocator.free(a);
    const b = allocator.dupeZ(u8, "b") catch |err| {
        std.log.err("{}", .{err});
        return err;
    };
    defer allocator.free(b);
    const c = allocator.dupeZ(u8, "c") catch unreachable;
    defer allocator.free(c);
    return a.len + b.len + c[1..].len;
}
