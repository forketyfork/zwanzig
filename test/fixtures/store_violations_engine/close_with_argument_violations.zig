const std = @import("std");
const posix = std.posix;
// zwanzig-disable: unused-decl

fn doubleClose(io: std.Io, dir: std.Io.Dir) !u64 {
    const file = try dir.openFile(io, "a", .{});
    file.close(io);
    file.close(io);
    return 1;
}

fn closeBeforeDeferredClose(io: std.Io, dir: std.Io.Dir) !u64 {
    const file = try dir.openFile(io, "a", .{});
    defer file.close(io);
    file.close(io);
    return 1;
}

fn useAfterClose(io: std.Io, dir: std.Io.Dir) !u64 {
    const file = try dir.openFile(io, "a", .{});
    file.close(io);
    return try file.length(io);
}

fn useOfParameterAfterClose(io: std.Io, file: std.Io.File) !u64 {
    file.close(io);
    return try file.length(io);
}

fn doubleCloseThroughAlias(fd: posix.fd_t) void {
    posix.close(fd);
    posix.close(fd);
}

fn leak(io: std.Io, dir: std.Io.Dir) !u64 {
    const file = try dir.openFile(io, "a", .{});
    return try file.length(io);
}

// CONFIG: {"use_widening": false}
// EXPECT: line=8 rule=store-violations-engine severity=error message=double-close
// EXPECT: line=15 rule=store-violations-engine severity=error message=double-close
// EXPECT: line=22 rule=store-violations-engine severity=error message=use after close
// EXPECT: line=27 rule=store-violations-engine severity=error message=use after close
// EXPECT: line=32 rule=store-violations-engine severity=error message=double-close
// EXPECT: line=36 rule=store-violations-engine severity=error message=resource leak
