const std = @import("std");

const Head = struct { name: []u8, endian: std.builtin.Endian };

const Request = struct { name: []u8, endian: std.builtin.Endian };

fn storesFieldOfPointee(r: *Request) void {
    var buf: [4]u8 = undefined;
    const local: Head = .{ .name = buf[0..], .endian = .big };
    const head = &local;
    r.name = head.name;
}

fn storesFieldWrittenThroughPointer(r: *Request, input: []u8) void {
    var buf: [4]u8 = undefined;
    var local: Head = .{ .name = input, .endian = .big };
    const head = &local;
    head.name = buf[0..];
    r.name = head.name;
}

fn returnsFieldOfPointee() []u8 {
    var buf: [4]u8 = undefined;
    const local: Head = .{ .name = buf[0..], .endian = .big };
    const head = &local;
    return head.name;
}

fn returnsPointerElementOfLocalSlice() *u32 {
    var x: u32 = 1;
    var pointers: [2]*u32 = .{ &x, &x };
    const view = pointers[0..];
    return view[0];
}

fn returnsLocalSlice() []u8 {
    var buf: [8]u8 = undefined;
    const view = buf[0..4];
    return view;
}

const Kind = enum { first, second };

fn returnsSliceThroughChosenPointer(kind: Kind) []u8 {
    var buf: [4]u8 = undefined;
    const first: Head = .{ .name = buf[0..], .endian = .big };
    const second: Head = .{ .name = buf[1..], .endian = .little };
    const head = switch (kind) {
        .first => &first,
        .second => &second,
    };
    return head.name;
}

// EXPECT: line=11 rule=stack-escape-engine severity=error message=Stack-backed value escapes via store through a pointer
// EXPECT: line=19 rule=stack-escape-engine severity=error message=Stack-backed value escapes via store through a pointer
// EXPECT: line=26 rule=stack-escape-engine severity=error message=Stack-backed value escapes via return value
// EXPECT: line=33 rule=stack-escape-engine severity=error message=Stack-backed value escapes via return value
// EXPECT: line=39 rule=stack-escape-engine severity=error message=Stack-backed value escapes via return value
// EXPECT: line=52 rule=stack-escape-engine severity=error message=Stack-backed value escapes via return value
