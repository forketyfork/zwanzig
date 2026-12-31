const std = @import("std");
const posix = std.posix;
const Allocator = std.mem.Allocator;
// zwanzig-disable: unused-decl

// Leaks are checked on normal returns only.

const Parser = struct {
    fn fail(_: *Parser, _: []const u8) error{Parse} {
        return error.Parse;
    }
};

fn unexpectedErrno(allocator: Allocator, rc: usize) ![]u8 {
    const b = try allocator.alloc(u8, 4);
    switch (posix.errno(rc)) {
        .SUCCESS => return b,
        else => |e| return posix.unexpectedErrno(e),
    }
}

fn functionThatReturnsErrors(allocator: Allocator, p: *Parser, c: bool) ![]u8 {
    const b = try allocator.alloc(u8, 4);
    if (c) return p.fail("message");
    return b;
}

fn functionOfUnknownType(allocator: Allocator, p: anytype, c: bool) ![]u8 {
    const b = try allocator.alloc(u8, 4);
    errdefer allocator.free(b);
    if (c) return p.fail("message");
    return b;
}

fn errorInField(allocator: Allocator, x: anytype) ![]u8 {
    const b = try allocator.alloc(u8, 4);
    errdefer allocator.free(b);
    if (x.err) |e| return e;
    return b;
}

fn mappedError(allocator: Allocator, r: *std.Io.Reader) ![]u8 {
    const b = try allocator.alloc(u8, 4);
    r.readSliceAll(b) catch |err| {
        return switch (err) {
            error.EndOfStream => error.Short,
            else => |e| e,
        };
    };
    return b;
}

fn mappedErrorInConst(allocator: Allocator, r: *std.Io.Reader, c: bool) ![]u8 {
    const b = try allocator.alloc(u8, 4);
    r.readSliceAll(b) catch |err| {
        const mapped = if (c) error.Short else err;
        return mapped;
    };
    return b;
}

fn castError(allocator: Allocator, r: *std.Io.Reader) ![]u8 {
    const b = try allocator.alloc(u8, 4);
    r.readSliceAll(b) catch |err| return @errorCast(err);
    return b;
}

fn descriptor(rc: usize) !posix.fd_t {
    const fd = try posix.open("a", .{}, 0);
    errdefer posix.close(fd);
    switch (posix.errno(rc)) {
        .SUCCESS => return fd,
        else => |e| return posix.unexpectedErrno(e),
    }
}

fn errorOfField(allocator: Allocator, x: anytype, c: bool) ![]u8 {
    const b = try allocator.alloc(u8, 4);
    errdefer allocator.free(b);
    if (c) return x.err.?;
    return b;
}

fn errorOfUnknownFunction(allocator: Allocator, x: anytype, c: bool) ![]u8 {
    const b = try allocator.alloc(u8, 4);
    errdefer allocator.free(b);
    if (c) {
        const e = x.toError();
        return e;
    }
    return b;
}

fn errorParameter(allocator: Allocator, e: anyerror, c: bool) ![]u8 {
    const b = try allocator.alloc(u8, 4);
    errdefer allocator.free(b);
    if (c) return e;
    return b;
}

fn errorFromBlock(allocator: Allocator, r: *std.Io.Reader, x: anytype) ![]u8 {
    const b = try allocator.alloc(u8, 4);
    errdefer allocator.free(b);
    r.readSliceAll(b) catch |err| return blk: {
        x.log(err);
        break :blk err;
    };
    return b;
}

// CONFIG: {"use_widening": false}
// EXPECT: none
