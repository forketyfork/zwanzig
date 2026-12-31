const std = @import("std");
const Allocator = std.mem.Allocator;
// zwanzig-disable: unused-decl

const Request = struct {
    name: []u8,

    fn deinit(self: *Request, allocator: Allocator) void {
        allocator.free(self.name);
    }
};

const Upload = struct {
    file: std.Io.File,

    fn deinit(self: *Upload, io: std.Io) void {
        self.file.close(io);
    }
};

const Pool = struct {
    fn acquire(_: *Pool, _: usize) *u64 {
        return undefined;
    }

    fn release(_: *Pool, _: *u64) void {}

    fn begin(_: *Pool, _: []const u8) u32 {
        return 0;
    }

    fn end(_: *Pool, _: u32) void {}
};

fn acquiredAndForgotten(pool: *Pool, size: usize) u64 {
    const a = pool.acquire(size);
    return a.*;
}

fn releasedTwice(pool: *Pool, size: usize) void {
    const a = pool.acquire(size);
    pool.release(a);
    pool.release(a);
}

fn usedAfterRelease(pool: *Pool, size: usize) u64 {
    const a = pool.acquire(size);
    pool.release(a);
    return a.*;
}

fn beginWithoutEnd(pool: *Pool, name: []const u8) usize {
    const a = pool.begin(name);
    _ = a;
    return name.len;
}

fn endedTwice(pool: *Pool, name: []const u8) void {
    const a = pool.begin(name);
    pool.end(a);
    pool.end(a);
}

fn usedAfterReleaseOfOwner(allocator: Allocator) !u8 {
    const name = try allocator.alloc(u8, 4);
    var request: Request = .{ .name = name };
    request.deinit(allocator);
    return name[0];
}

fn freedAfterReleaseOfOwner(allocator: Allocator) !void {
    const name = try allocator.alloc(u8, 4);
    var request: Request = .{ .name = name };
    request.deinit(allocator);
    allocator.free(name);
}

fn closedAfterReleaseOfOwner(io: std.Io, dir: std.Io.Dir) !void {
    const file = try dir.openFile(io, "a", .{});
    var upload: Upload = .{ .file = file };
    upload.deinit(io);
    file.close(io);
}

// CONFIG: {"use_widening": false, "resource_models": [{"kind": "alloc", "method_name": "acquire"}, {"kind": "free", "method_name": "release"}, {"kind": "open", "method_name": "begin"}, {"kind": "close", "method_name": "end"}, {"kind": "free_owned", "method_name": "deinit"}]}
// EXPECT: line=36 rule=store-violations-engine severity=error message=resource leak
// EXPECT: line=43 rule=store-violations-engine severity=error message=double-free
// EXPECT: line=49 rule=store-violations-engine severity=error message=use after free
// EXPECT: line=53 rule=store-violations-engine severity=error message=resource leak
// EXPECT: line=61 rule=store-violations-engine severity=error message=double-close
// EXPECT: line=68 rule=store-violations-engine severity=error message=use after free
// EXPECT: line=75 rule=store-violations-engine severity=error message=double-free
// EXPECT: line=82 rule=store-violations-engine severity=error message=double-close
