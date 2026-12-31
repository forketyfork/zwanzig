// zwanzig-disable: unused-decl
const std = @import("std");

const Result = enum { started, unsupported };
const Options = struct { read: *const fn (*u32) callconv(.c) Result };

// It is not known that `result` is no error, and with it that the `errdefer` does not run.
pub fn compared(allocator: std.mem.Allocator, options: Options) !Result {
    const p = try allocator.create(u32);
    errdefer allocator.destroy(p);
    const result = options.read(p);
    if (result != .started) allocator.destroy(p);
    return result;
}

pub fn chosen(allocator: std.mem.Allocator, options: Options) !Result {
    const p = try allocator.create(u32);
    errdefer allocator.destroy(p);
    const result = options.read(p);
    switch (result) {
        .started => {},
        else => allocator.destroy(p),
    }
    return result;
}

pub fn releasedTwiceOnError(allocator: std.mem.Allocator, options: Options) !Result {
    const p = try allocator.create(u32);
    errdefer allocator.destroy(p);
    const result = options.read(p);
    allocator.destroy(p);
    if (result != .started) return error.Unsupported;
    return result;
}

// CONFIG: {"use_widening": false}
// EXPECT: line=29 rule=store-violations-engine severity=error message=double-free
