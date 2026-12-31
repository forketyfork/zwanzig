const std = @import("std");
const posix = std.posix;
const linux = std.os.linux;
const Io = std.Io;
// zwanzig-disable: unused-decl, swallowed-error

const Loop = struct {
    fn close(_: *Loop, _: anytype) error{Closed}!void {}
};

fn withArgument(io: std.Io, dir: std.Io.Dir) !u64 {
    var file = try dir.openFile(io, "a", .{});
    defer file.close(io);
    return 1;
}

fn withoutDefer(io: std.Io, dir: std.Io.Dir) !u64 {
    var file = try dir.openFile(io, "a", .{});
    file.close(io);
    return 1;
}

fn directory(io: std.Io) !u64 {
    var dir = try std.Io.Dir.cwd().openDir(io, "a", .{});
    defer dir.close(io);
    return 1;
}

fn payload(io: std.Io, dir: std.Io.Dir) u64 {
    if (dir.openFile(io, "a", .{})) |file| {
        file.close(io);
    } else |_| {}
    return 1;
}

fn throughTheType(io: std.Io, dir: std.Io.Dir) !u64 {
    const file = try dir.openFile(io, "a", .{});
    Io.File.close(file, io);
    return 1;
}

fn throughAnAlias() !u64 {
    const fd = try posix.open("a", .{}, 0);
    defer posix.close(fd);
    return 1;
}

fn discardedResult() !u64 {
    const fd = try posix.open("a", .{}, 0);
    _ = linux.close(fd);
    return 1;
}

fn discardedResultInDefer() !u64 {
    const fd = try posix.open("a", .{}, 0);
    defer _ = linux.close(fd);
    return 1;
}

fn storedResult() !usize {
    const fd = try posix.open("a", .{}, 0);
    const result = linux.close(fd);
    return result;
}

fn returnedResult() !void {
    const fd = try posix.open("a", .{}, 0);
    return posix.close(fd);
}

fn rawHandle(io: std.Io, dir: std.Io.Dir) !u64 {
    const file = try dir.openFile(io, "a", .{});
    defer posix.close(file.handle);
    return 1;
}

fn argumentOfAMethod(loop: *Loop, io: std.Io, dir: std.Io.Dir) !u64 {
    const file = try dir.openFile(io, "a", .{});
    try loop.close(file);
    return 1;
}

fn argumentOfAMethodInDefer(loop: *Loop, io: std.Io, dir: std.Io.Dir) !u64 {
    const file = try dir.openFile(io, "a", .{});
    defer loop.close(file) catch {};
    return 1;
}

fn handlerAfterClose(loop: *Loop, io: std.Io, dir: std.Io.Dir) !u64 {
    const file = try dir.openFile(io, "a", .{});
    loop.close(file) catch return 0;
    return 1;
}

fn wrappedDescriptor(io: std.Io, fd: posix.fd_t) u64 {
    const file: std.Io.File = .{ .handle = fd, .flags = .{ .nonblocking = false } };
    file.close(io);
    return 1;
}

fn wrappedDescriptorInDefer(io: std.Io, fd: posix.fd_t) u64 {
    const file: std.Io.File = .{ .handle = fd, .flags = .{ .nonblocking = false } };
    defer file.close(io);
    return 1;
}

// CONFIG: {"use_widening": false}
// EXPECT: none
