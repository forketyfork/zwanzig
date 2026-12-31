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
