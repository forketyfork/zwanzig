const std = @import("std");
const Allocator = std.mem.Allocator;
// zwanzig-disable: unused-decl

// A release through a model ends only the resource, and nothing else that the call or the owner got.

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

fn parse(allocator: Allocator, text: []const u8) !Request {
    return .{ .name = try allocator.dupe(u8, text) };
}

fn send(_: Allocator, _: []const u8) !void {}

fn argumentsOfConstructor(allocator: Allocator, text: []const u8) !void {
    var request = try parse(allocator, text);
    request.deinit(allocator);
    try send(allocator, text);
}

fn deferredRelease(allocator: Allocator, text: []const u8) !void {
    {
        var request = try parse(allocator, text);
        defer request.deinit(allocator);
    }
    {
        var request = try parse(allocator, text);
        defer request.deinit(allocator);
    }
    try send(allocator, text);
}

fn releaseOnError(allocator: Allocator, text: []const u8) !Request {
    var request = try parse(allocator, text);
    errdefer request.deinit(allocator);
    if (text.len == 0) return error.Empty;
    try send(allocator, text);
    return request;
}

fn releaseInLoop(allocator: Allocator, texts: []const []const u8) !void {
    for (texts) |text| {
        var request = try parse(allocator, text);
        request.deinit(allocator);
        try send(allocator, text);
    }
}

fn receiverOfConstructor(allocator: Allocator, client: anytype) !void {
    var response = client.fetch(allocator);
    response.deinit(allocator);
    var second = client.fetch(allocator);
    second.deinit(allocator);
}

fn ownedHandle(io: std.Io, dir: std.Io.Dir) !void {
    const file = try dir.openFile(io, "a", .{});
    var upload: Upload = .{ .file = file };
    upload.deinit(io);
    _ = try dir.statFile(io, "a", .{});
}

fn handleLentToConstructor(allocator: Allocator, io: std.Io, dir: std.Io.Dir, format: anytype) !void {
    var file = try dir.openFile(io, "a", .{});
    defer file.close(io);
    var parsed = try format.load(allocator, io, file);
    parsed.deinit(allocator);
}

fn memoryLentToConstructor(allocator: Allocator, format: anytype) !u8 {
    const text = try allocator.alloc(u8, 4);
    defer allocator.free(text);
    var parsed = try format.load(allocator, text);
    parsed.deinit(allocator);
    return text[0];
}

fn ownedMemory(allocator: Allocator) !void {
    const name = try allocator.alloc(u8, 4);
    var request: Request = .{ .name = name };
    defer request.deinit(allocator);
}

fn poolMemory(pool: *Pool, size: usize) void {
    const a = pool.acquire(size);
    pool.release(a);
    const b = pool.acquire(size);
    pool.release(b);
}

fn poolSession(pool: *Pool, name: []const u8) usize {
    const a = pool.begin(name);
    pool.end(a);
    const b = pool.begin(name);
    defer pool.end(b);
    return name.len;
}

// CONFIG: {"use_widening": false, "resource_models": [{"kind": "alloc", "method_name": "acquire"}, {"kind": "free", "method_name": "release"}, {"kind": "open", "method_name": "begin"}, {"kind": "close", "method_name": "end"}, {"kind": "free_owned", "method_name": "deinit"}]}
// EXPECT: none
