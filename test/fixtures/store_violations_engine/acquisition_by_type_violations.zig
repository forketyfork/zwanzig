const std = @import("std");
const posix = std.posix;
const Allocator = std.mem.Allocator;
// zwanzig-disable: unused-decl, swallowed-error, empty-catch-engine

fn allocatorOfAnyName(gpa: Allocator) !void {
    const buf = try gpa.alloc(u8, 4);
    gpa.free(buf);
    gpa.free(buf);
}

fn useAfterFreeInArena(arena: Allocator) !u8 {
    const buf = try arena.alloc(u8, 4);
    arena.free(buf);
    return buf[0];
}

const Pool = struct {
    alloc: Allocator,

    fn count(self: *Pool) !usize {
        const buf = try self.alloc.alloc(u8, 4);
        return buf.len;
    }
};

fn otherAllocatingFunctions(gpa: Allocator, parts: []const []const u8) !usize {
    const joined = try std.mem.join(gpa, " ", parts);
    const text = try gpa.dupeZ(u8, "a");
    const list = try gpa.alignedAlloc(u8, .of(u64), 8);
    return joined.len + text.len + list.len;
}

fn openRead(path: []const u8) !posix.fd_t {
    const fd = try posix.open(path, .{}, 0);
    return fd;
}

fn openedByFunction() !void {
    const fd = try openRead("a");
    std.log.debug("{}", .{fd});
}

fn discardedOnNormalPath(gpa: Allocator, reader: *std.Io.Reader) !u8 {
    const buf = try gpa.alloc(u8, 4);
    const byte = try reader.takeByte();
    const other = try gpa.alloc(u8, 4);
    defer gpa.free(other);
    buf[0] = byte;
    return byte;
}

fn reallocated(gpa: Allocator, old: []u8) !usize {
    const buf = try gpa.realloc(old, 8);
    return buf.len;
}

fn createdAndDiscarded(io: std.Io, dir: std.Io.Dir) !void {
    _ = try dir.createFile(io, "a", .{});
}

const Elsewhere = @import("not_analyzed.zig").Allocator;

fn nameOfUnknownType(allocator: Elsewhere) !void {
    const buf = try allocator.alloc(u8, 4);
    allocator.free(buf);
    allocator.free(buf);
}

fn openEither(c: bool) !posix.fd_t {
    return if (c) try posix.open("a", .{}, 0) else try posix.open("b", .{}, 0);
}

fn openLater() !posix.fd_t {
    var fd: posix.fd_t = undefined;
    fd = try posix.open("a", .{}, 0);
    return fd;
}

fn openWrapped() !std.Io.File {
    const fd = try posix.open("a", .{}, 0);
    return .{ .handle = fd, .flags = .{ .nonblocking = false } };
}

fn openRaw() !posix.fd_t {
    const rc = std.os.linux.open("a", .{}, 0);
    return @intCast(rc);
}

fn otherFormsOfOpen() !void {
    const either = try openEither(true);
    const later = try openLater();
    const wrapped = try openWrapped();
    const raw = try openRaw();
    std.log.debug("{} {} {} {}", .{ either, later, wrapped.handle, raw });
}

const Parser = struct {
    size: usize,

    fn init(gpa: Allocator) !Parser {
        const buf = try gpa.alloc(u8, 4);
        return .{ .size = buf.len };
    }
};

fn otherInitWithArena(arena: *std.heap.ArenaAllocator) void {
    var list = std.array_list.Managed(u8).init(arena.allocator());
    defer list.deinit();
}

const ParseError = enum { None, Unexpected };

fn enumWithNameOfErrorSet(gpa: Allocator) !ParseError {
    const buf = try gpa.alloc(u8, 4);
    buf[0] = 1;
    return ParseError.Unexpected;
}

fn allocatorFromSwitch(debug: bool) !usize {
    var state: std.heap.DebugAllocator(.{}) = .init;
    const allocator = switch (debug) {
        true => state.allocator(),
        false => std.heap.smp_allocator,
    };
    const buf = try allocator.alloc(u8, 4);
    return buf.len;
}

fn allocatorFromBlock(debug: bool) !usize {
    var state: std.heap.DebugAllocator(.{}) = .init;
    const allocator = blk: {
        if (debug) break :blk state.allocator();
        break :blk @as(Allocator, std.heap.page_allocator);
    };
    const buf = try allocator.alloc(u8, 4);
    return buf.len;
}

// CONFIG: {"use_widening": false}
// EXPECT: line=9 rule=store-violations-engine severity=error message=double-free
// EXPECT: line=15 rule=store-violations-engine severity=error message=use after free
// EXPECT: line=22 rule=store-violations-engine severity=error message=resource leak
// EXPECT: line=28 rule=store-violations-engine severity=error message=resource leak
// EXPECT: line=29 rule=store-violations-engine severity=error message=resource leak
// EXPECT: line=30 rule=store-violations-engine severity=error message=resource leak
// EXPECT: line=40 rule=store-violations-engine severity=error message=resource leak
// EXPECT: line=45 rule=store-violations-engine severity=error message=resource leak
// EXPECT: line=54 rule=store-violations-engine severity=error message=resource leak
// EXPECT: line=59 rule=store-violations-engine severity=error message=resource leak
// EXPECT: line=67 rule=store-violations-engine severity=error message=double-free
// EXPECT: line=91 rule=store-violations-engine severity=error message=resource leak
// EXPECT: line=92 rule=store-violations-engine severity=error message=resource leak
// EXPECT: line=93 rule=store-violations-engine severity=error message=resource leak
// EXPECT: line=94 rule=store-violations-engine severity=error message=resource leak
// EXPECT: line=102 rule=store-violations-engine severity=error message=resource leak
// EXPECT: line=115 rule=store-violations-engine severity=error message=resource leak
// EXPECT: line=126 rule=store-violations-engine severity=error message=resource leak
// EXPECT: line=136 rule=store-violations-engine severity=error message=resource leak
