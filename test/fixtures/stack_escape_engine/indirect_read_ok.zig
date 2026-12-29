// EXPECT: none
const std = @import("std");

const Head = struct { name: []u8, endian: std.builtin.Endian };

const Request = struct { name: []u8, endian: std.builtin.Endian };

// A field read through a pointer to a local yields what the field holds, not the address of
// the local.
fn storesFieldValue(r: *Request, input: []u8) void {
    const local: Head = .{ .name = input, .endian = .big };
    const head = &local;
    r.endian = head.endian;
    r.name = head.name;
}

fn returnsFieldValue(input: []u8) std.builtin.Endian {
    const local: Head = .{ .name = input, .endian = .big };
    const head = &local;
    return head.endian;
}

// The length and the scalar elements of a view of a local array are copies.
fn storesScalarsOfLocalSlice(r: *Request, out: *std.builtin.Endian) void {
    var buf: [8]u8 = undefined;
    const view = buf[0..4];
    const whole = &buf;
    r.name.len = view.len;
    r.name[0] = view[0];
    r.name[1] = whole[1];
    out.* = @enumFromInt(view[0]);
}

fn returnsLengthOfLocalSlice() usize {
    var buf: [8]u8 = undefined;
    const view = buf[0..4];
    return view.len;
}

fn returnsElementOfLocalSlice() u8 {
    var buf: [8]u8 = undefined;
    const view = buf[0..4];
    return view[0];
}

fn returnsElementThroughArrayPointer() u8 {
    var buf: [8]u8 = undefined;
    const whole = &buf;
    return whole[1];
}
