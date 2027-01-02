// zwanzig-disable: unused-decl
const std = @import("std");
const Allocator = std.mem.Allocator;
const File = std.Io.File;

// `null` and `undefined` name no resource. What an earlier round released is not in the variable
// that starts with one of them.

extern fn ready() bool;
extern fn exec(message: *?[]u8) void;
extern fn fill(buf: *[]u8) void;
extern fn openFd(fd: *std.posix.fd_t) void;

pub fn outParameter(allocator: Allocator, n: usize) void {
    for (0..n) |_| {
        var message: ?[]u8 = null;
        exec(&message);
        if (message) |text| allocator.free(text);
    }
}

pub fn undefinedOutParameter(allocator: Allocator, n: usize) void {
    for (0..n) |_| {
        var buf: []u8 = undefined;
        fill(&buf);
        allocator.free(buf);
    }
}

pub fn undefinedHandle(n: usize) void {
    for (0..n) |_| {
        var fd: std.posix.fd_t = undefined;
        openFd(&fd);
        _ = std.posix.system.close(fd);
    }
}

pub fn openedAgain(io: std.Io, dir: std.Io.Dir) !void {
    var file: ?File = null;
    while (ready()) {
        if (file == null) file = try dir.openFile(io, "a", .{});
        if (ready()) {
            file.?.close(io);
            file = null;
        }
    }
    if (file) |last| last.close(io);
}

pub fn integerStates(allocator: Allocator, start: u32) !void {
    var buf: []u8 = undefined;
    state: switch (start) {
        0 => {
            buf = try allocator.alloc(u8, 1);
            continue :state 7;
        },
        1, 5...9 => allocator.free(buf),
        else => {},
    }
}

// EXPECT: none
