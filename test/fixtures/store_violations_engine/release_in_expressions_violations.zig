const std = @import("std");
const posix = std.posix;
const linux = std.os.linux;
const Allocator = std.mem.Allocator;
// zwanzig-disable: unused-decl, swallowed-error, empty-catch-engine

const Loop = struct {
    n: u8,

    fn close(_: *Loop, _: anytype) error{Failed}!void {}

    fn get(_: *Loop) std.Io.File {
        return undefined;
    }
};

fn freedArgumentOfClose(loop: *Loop, allocator: Allocator) !void {
    const b = try allocator.alloc(u8, 1);
    allocator.free(b);
    loop.close(b) catch {};
}

fn closeOfDestroyed(allocator: Allocator) !void {
    const c = try allocator.create(Loop);
    allocator.destroy(c);
    c.close(1) catch {};
}

fn freeOfLocal(allocator: Allocator, n: u8) void {
    var s = Loop{ .n = n };
    allocator.destroy(&s);
}

fn closeOfLiteral(io: std.Io) void {
    const file: std.Io.File = .{ .handle = 0, .flags = .{ .nonblocking = false } };
    file.close(io);
}

fn closeThenRawClose(io: std.Io, dir: std.Io.Dir) !void {
    const file = try dir.openFile(io, "a", .{});
    file.close(io);
    posix.close(file.handle);
}

fn rawCloseTwice(io: std.Io, dir: std.Io.Dir) !void {
    const file = try dir.openFile(io, "a", .{});
    posix.close(file.handle);
    posix.close(file.handle);
}

fn closeThenCloseAsArgument(loop: *Loop, io: std.Io, dir: std.Io.Dir) !void {
    const file = try dir.openFile(io, "a", .{});
    file.close(io);
    loop.close(file) catch {};
}

fn rawCloseThenCloseOfParameter(io: std.Io, file: std.Io.File) void {
    posix.close(file.handle);
    file.close(io);
}

fn socketTwice(s: std.Io.net.Socket, io: std.Io) void {
    s.close(io);
    s.close(io);
}

fn storedResultTwice(fd: posix.fd_t) usize {
    const r = linux.close(fd);
    _ = linux.close(fd);
    return r;
}

fn elementOfFreedList(allocator: Allocator, list: [][]u8) void {
    allocator.free(list);
    allocator.free(list[0]);
}

fn unknownElementOfFreedList(allocator: Allocator, list: [][]u8, i: usize) void {
    allocator.free(list);
    allocator.free(list[i]);
}

fn freedArgumentOfInlinedFunction(allocator: Allocator) !void {
    const buf = try allocator.alloc(u8, 4);
    allocator.free(buf);
    show(buf);
}

fn show(_: []const u8) void {}

// CONFIG: {"use_widening": false}
// EXPECT: line=20 rule=store-violations-engine severity=error message=use after free
// EXPECT: line=26 rule=store-violations-engine severity=error message=use after free
// EXPECT: line=31 rule=store-violations-engine severity=error message=free without tracked allocation
// EXPECT: line=36 rule=store-violations-engine severity=error message=close without tracked open
// EXPECT: line=42 rule=store-violations-engine severity=error message=double-close
// EXPECT: line=48 rule=store-violations-engine severity=error message=double-close
// EXPECT: line=54 rule=store-violations-engine severity=error message=double-close
// EXPECT: line=59 rule=store-violations-engine severity=error message=double-close
// EXPECT: line=64 rule=store-violations-engine severity=error message=double-close
// EXPECT: line=69 rule=store-violations-engine severity=error message=double-close
// EXPECT: line=75 rule=store-violations-engine severity=error message=use after free
// EXPECT: line=80 rule=store-violations-engine severity=error message=use after free
// EXPECT: line=86 rule=store-violations-engine severity=error message=use after free
