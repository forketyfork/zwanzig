// zwanzig-disable: unused-decl
const std = @import("std");
const Allocator = std.mem.Allocator;

// A resource is lost where the last variable that names it ends.

extern fn cond() bool;
extern fn stop() noreturn;

pub fn endlessLoop(allocator: Allocator) !void {
    while (true) {
        const buf = try allocator.alloc(u8, 1);
        buf[0] = 1;
    }
}

pub fn beforeEndOfProgram(allocator: Allocator) !void {
    if (cond()) {
        const buf = try allocator.alloc(u8, 1);
        buf[0] = 1;
        stop();
    }
    if (cond()) {
        const text = try allocator.alloc(u8, 1);
        text[0] = 1;
        @panic("no way on");
    }
}

pub fn hasOtherName(allocator: Allocator) !void {
    var name: []u8 = &.{};
    {
        const buf = try allocator.alloc(u8, 1);
        name = buf;
    }
    allocator.free(name);
}

const Holder = struct { buf: []u8 };

pub fn hasOwner(allocator: Allocator) !void {
    var holder: Holder = .{ .buf = &.{} };
    {
        const buf = try allocator.alloc(u8, 1);
        holder = .{ .buf = buf };
    }
    allocator.free(holder.buf);
}

pub fn elementsInLoop(allocator: Allocator, list: [][]u8) !void {
    for (0..list.len) |i| list[i] = try allocator.alloc(u8, 1);
    for (list) |item| allocator.free(item);
}

pub fn returnedOnError(allocator: Allocator) !void {
    if (cond()) {
        const buf = try allocator.alloc(u8, 1);
        errdefer allocator.free(buf);
        if (cond()) return error.Failed;
        allocator.free(buf);
    }
}

// There are more paths here than states that the engine keeps for a place.
pub fn independent(allocator: Allocator) !void {
    if (cond()) {
        const a = try allocator.alloc(u8, 1);
        a[0] = 1;
    }
    if (cond()) {
        const b = try allocator.alloc(u8, 1);
        b[0] = 1;
    }
    if (cond()) {
        const c = try allocator.alloc(u8, 1);
        c[0] = 1;
    }
    if (cond()) {
        const d = try allocator.alloc(u8, 1);
        d[0] = 1;
    }
    if (cond()) {
        const e = try allocator.alloc(u8, 1);
        e[0] = 1;
    }
    if (cond()) {
        const f = try allocator.alloc(u8, 1);
        f[0] = 1;
    }
    if (cond()) {
        const g = try allocator.alloc(u8, 1);
        g[0] = 1;
    }
}

// EXPECT: line=12 rule=store-violations-engine severity=error message=resource leak
// EXPECT: line=67 rule=store-violations-engine severity=error message=resource leak
// EXPECT: line=71 rule=store-violations-engine severity=error message=resource leak
// EXPECT: line=75 rule=store-violations-engine severity=error message=resource leak
// EXPECT: line=79 rule=store-violations-engine severity=error message=resource leak
// EXPECT: line=83 rule=store-violations-engine severity=error message=resource leak
// EXPECT: line=87 rule=store-violations-engine severity=error message=resource leak
// EXPECT: line=91 rule=store-violations-engine severity=error message=resource leak
