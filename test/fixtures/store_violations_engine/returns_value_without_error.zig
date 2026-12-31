// zwanzig-disable: unused-decl
const std = @import("std");

fn foo() !u8 {
    return error.Bad;
}

// `try` and `catch 0` leave a value that is no error, so the `errdefer` does not run at the `return`.
pub fn defaultValue(allocator: std.mem.Allocator) !u8 {
    const p = try allocator.alloc(u8, 4);
    errdefer allocator.free(p);
    const n = foo() catch 0;
    allocator.free(p);
    return n;
}

pub fn unwrappedValue(allocator: std.mem.Allocator) !u8 {
    const p = try allocator.alloc(u8, 4);
    errdefer allocator.free(p);
    const n = try foo();
    allocator.free(p);
    return n;
}

// Here `n` can be the error: the `errdefer` then frees the memory a second time.
pub fn errorUnion(allocator: std.mem.Allocator) !u8 {
    const p = try allocator.alloc(u8, 4);
    errdefer allocator.free(p);
    const n = foo();
    allocator.free(p);
    return n;
}

// EXPECT: line=28 rule=store-violations-engine severity=error message=double-free
