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

const Window = struct { min: u64, max: u64, count: u32 };

const Windows = struct { accounts: Window, transfers: Window };

const Kind = enum { accounts, transfers };

// A pointer chosen among the fields of a local copy: what is read through it is a copy too.
fn storesScalarsThroughChosenPointer(r: *Window, source: *const [2]Windows, kind: Kind, flag: bool) void {
    const local = source[0];
    const by_switch = switch (kind) {
        .accounts => &local.accounts,
        .transfers => &local.transfers,
    };
    r.min = by_switch.min;
    const by_if = if (flag) &local.accounts else &local.transfers;
    r.max = by_if.max;
    const by_block = blk: {
        if (flag) break :blk &local.accounts;
        break :blk &local.transfers;
    };
    r.count = by_block.count;
}

fn returnsScalarThroughOptionalPointer(maybe: ?*const Window) std.builtin.Endian {
    const local: Head = .{ .name = &.{}, .endian = .big };
    _ = maybe;
    const fallback: ?*const Head = null;
    const head = fallback orelse &local;
    return head.endian;
}

const Header = extern struct { size: u32, flags: u16, kind: u16 };

// A struct whose fields are all scalars holds no pointer, so a copy of one has no origin.
fn returnsStructOfScalars() Header {
    var headers: [4]Header = undefined;
    const view: []Header = headers[0..];
    return view[0];
}
