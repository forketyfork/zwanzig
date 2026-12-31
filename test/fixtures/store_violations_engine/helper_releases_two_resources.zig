// zwanzig-disable: unused-decl
const std = @import("std");
const system = std.posix.system;

fn close(fd: std.posix.fd_t) void {
    _ = system.close(fd);
}

pub fn closeBoth(a: std.posix.fd_t, b: std.posix.fd_t) void {
    close(a);
    close(b);
}

pub fn closeBothOnError(a: std.posix.fd_t, b: std.posix.fd_t) !void {
    errdefer {
        close(a);
        close(b);
    }
    try use(a, b);
}

fn use(a: std.posix.fd_t, b: std.posix.fd_t) !void {
    if (a == b) return error.SameFile;
}

// EXPECT: none
