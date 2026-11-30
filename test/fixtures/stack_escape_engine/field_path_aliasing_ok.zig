const std = @import("std");

const Holder = struct { local: []u8, safe: []u8 };

const Counter = struct { count: u32 };

// A write to one field of an element leaves the other fields of the elements alone.
fn elementSiblingRead(a: []u8, b: []u8, c: []u8, d: []u8) []u8 {
    var buf: [4]u8 = undefined;
    var hs: [2]Holder = .{ .{ .local = a, .safe = b }, .{ .local = c, .safe = d } };
    hs[0].local = buf[0..];
    return hs[0].safe;
}

// Writing an element of a heap slice does not change where the slice points.
fn heapElementWritten(allocator: std.mem.Allocator) !*u8 {
    const heap = try allocator.alloc(u8, 4);
    heap[0] = 0;
    return &heap[1];
}

fn heapPointerElementWritten(allocator: std.mem.Allocator) !**const u8 {
    const ptrs = try allocator.alloc(*const u8, 4);
    ptrs[0] = &static_byte;
    return &ptrs[1];
}

const static_byte: u8 = 0;

// The field holds a pointer, so its pointee's fields are not in this frame.
fn pointerFieldOfUnresolvedType(ptr: *Counter) *u32 {
    const h = struct { p: @TypeOf(ptr) }{ .p = ptr };
    return &h.p.count;
}

fn pointerElementField(ptrs: [2]*Counter) *u32 {
    var local = ptrs;
    _ = &local;
    return &local[0].count;
}

// EXPECT: none
