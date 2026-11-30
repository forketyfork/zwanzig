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

const Slot = struct { done: bool = false };

const Pool = struct {
    slots: [2]Slot = .{ .{}, .{} },

    fn freeSlot(self: *Pool) ?*Slot {
        return &self.slots[0];
    }

    // `slot` points into `self`, as `freeSlot`'s return type says, so `&slot.done` does too.
    fn claim(self: *Pool, allocator: std.mem.Allocator) !*Job {
        const slot = self.freeSlot() orelse return error.Busy;
        const job = try allocator.create(Job);
        job.* = .{ .done = &slot.done };
        return job;
    }
};

const Job = struct { done: *bool };

const Record = struct { done: *bool, flag: bool };

// What is stored through a pointer does not change where the pointer points.
fn fieldAddressThroughWrittenPointer(record: *Record) *bool {
    var local = false;
    record.* = .{ .done = &local, .flag = false };
    record.done = &record.flag;
    return &record.flag;
}

// EXPECT: none
