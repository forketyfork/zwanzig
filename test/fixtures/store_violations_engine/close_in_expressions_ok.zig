const std = @import("std");
const posix = std.posix;
const linux = std.os.linux;
// zwanzig-disable: unused-decl, swallowed-error, empty-catch-engine

const Loop = struct {
    n: u8,

    fn close(_: *Loop, _: anytype) error{Failed}!void {}

    fn get(_: *Loop) std.Io.File {
        return undefined;
    }
};

fn elementsOfPipe(io: std.Io) !void {
    const fds = try posix.pipe();
    defer posix.close(fds[0]);
    defer posix.close(fds[1]);
    _ = io;
}

fn elementsOfParameter(io: std.Io, files: [2]std.Io.File) void {
    files[0].close(io);
    files[1].close(io);
}

fn unknownElement(fds: []posix.fd_t) void {
    var i: usize = 0;
    while (i < fds.len) : (i += 1) posix.close(fds[i]);
}

fn descriptorsOfResults(a: *Loop, b: *Loop) void {
    posix.close(a.get().handle);
    posix.close(b.get().handle);
}

fn deferredBranches(io: std.Io, dir: std.Io.Dir, k: bool) !u8 {
    const file = try dir.openFile(io, "a", .{});
    defer if (k) file.close(io) else file.close(io);
    return 1;
}

fn deferredSwitch(io: std.Io, dir: std.Io.Dir, k: u8) !u8 {
    const file = try dir.openFile(io, "a", .{});
    defer switch (k) {
        0 => file.close(io),
        else => posix.close(file.handle),
    };
    return 1;
}

fn deferredCatch(loop: *Loop, io: std.Io, dir: std.Io.Dir) !u8 {
    const file = try dir.openFile(io, "a", .{});
    defer loop.close(file) catch file.close(io);
    return 1;
}

fn closeAfterFailedClose(loop: *Loop, io: std.Io, dir: std.Io.Dir) !u8 {
    const file = try dir.openFile(io, "a", .{});
    loop.close(file) catch file.close(io);
    return 1;
}

fn comparedResult() !u8 {
    const fd = try posix.open("a", .{}, 0);
    if (linux.close(fd) != 0) return error.X;
    return 1;
}

fn errnoInSwitch() !u8 {
    const fd = try posix.open("a", .{}, 0);
    switch (posix.errno(linux.close(fd))) {
        .SUCCESS => {},
        else => {},
    }
    return 1;
}

fn discardedErrno() !u8 {
    const fd = try posix.open("a", .{}, 0);
    _ = posix.errno(posix.system.close(fd));
    return 1;
}

fn deferredAssert() !u8 {
    const fd = try posix.open("a", .{}, 0);
    defer std.debug.assert(linux.close(fd) == 0);
    return 1;
}

fn conditionWithPayload(loop: *Loop, io: std.Io, dir: std.Io.Dir) !u8 {
    const file = try dir.openFile(io, "a", .{});
    if (loop.close(file)) |_| {} else |_| {}
    return 1;
}

fn nosuspendClose(io: std.Io, dir: std.Io.Dir) !u8 {
    const file = try dir.openFile(io, "a", .{});
    nosuspend file.close(io);
    return 1;
}

fn wrappedOpenedDescriptor(io: std.Io) !u8 {
    const fd = try posix.open("a", .{}, 0);
    const file: std.Io.File = .{ .handle = fd, .flags = .{ .nonblocking = false } };
    file.close(io);
    return 1;
}

fn wrappedOpenedDescriptorInDefer(io: std.Io) !u8 {
    const fd = try posix.open("a", .{}, 0);
    const file: std.Io.File = .{ .handle = fd, .flags = .{ .nonblocking = false } };
    defer file.close(io);
    return 1;
}

fn errdeferredBranches(io: std.Io, dir: std.Io.Dir, k: bool) !std.Io.File {
    const file = try dir.openFile(io, "a", .{});
    errdefer if (k) file.close(io) else file.close(io);
    if (k) return error.X;
    return file;
}

// CONFIG: {"use_widening": false}
// EXPECT: none
