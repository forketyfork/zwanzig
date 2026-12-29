// EXPECT: none
// A view of a local buffer does not escape when the function returns a scalar read through
// it, a copy of it, or a view of memory that outlives the function.
const std = @import("std");
const fmt = std.fmt;

const Header = extern struct { size: u32, flags: u16, kind: u16 };
const elf = @import("elf.zig");

fn callersBuffer(buf: []u8, n: u32) ![]u8 {
    return std.fmt.bufPrint(buf, "{d}", .{n});
}

fn callersBufferViaLocal(buf: []u8, n: u32) ![]const u8 {
    const text = try fmt.bufPrint(buf, " {d} ", .{n});
    return std.mem.trim(u8, text, " ");
}

fn heapCopy(gpa: std.mem.Allocator, n: u32) ![]u8 {
    var buf: [32]u8 = undefined;
    return gpa.dupe(u8, try std.fmt.bufPrint(&buf, "{d}", .{n}));
}

fn viewOfHeap(gpa: std.mem.Allocator, text: []const u8) ![]const u8 {
    return std.mem.trim(u8, try gpa.dupe(u8, text), " ");
}

fn viewOfLiteral() []const u8 {
    return std.mem.trim(u8, " static ", " ");
}

fn bytesByValue(n: u32) [4]u8 {
    var value = n;
    return std.mem.asBytes(&value).*;
}

fn parsed(n: u32) !u32 {
    var buf: [32]u8 = undefined;
    const text = try std.fmt.bufPrint(&buf, "{d}", .{n});
    return std.fmt.parseInt(u32, text, 10);
}

fn compared(n: u32, other: []const u8) !bool {
    var buf: [32]u8 = undefined;
    const text = try std.fmt.bufPrint(&buf, "{d}", .{n});
    return std.mem.eql(u8, text, other);
}

fn length(n: u32) !usize {
    var buf: [32]u8 = undefined;
    const text = try std.fmt.bufPrint(&buf, "{d}", .{n});
    return text.len;
}

fn first(n: u32) !u8 {
    var buf: [32]u8 = undefined;
    const text = try std.fmt.bufPrint(&buf, "{d}", .{n});
    return text[0];
}

fn lengthOfCall(n: u32) usize {
    var buf: [32]u8 = undefined;
    return (std.fmt.bufPrint(&buf, "{d}", .{n}) catch unreachable).len;
}

fn lengthWithFallback(n: u32) usize {
    var buf: [32]u8 = undefined;
    const text = std.fmt.bufPrint(&buf, "{d}", .{n}) catch "?";
    return text.len;
}

fn lengthThroughAlias(n: u32) !usize {
    var buf: [32]u8 = undefined;
    const text = try fmt.bufPrint(&buf, "{d}", .{n});
    return text.len;
}

fn firstOfTrimmed(n: u32) !u8 {
    var buf: [32]u8 = undefined;
    const trimmed = std.mem.trim(u8, try std.fmt.bufPrint(&buf, " {d} ", .{n}), " ");
    return trimmed[trimmed.len - 1];
}

fn firstUpToSentinel() u8 {
    var buf: [32]u8 = @splat(0);
    const text = std.mem.sliceTo(&buf, 0);
    return text[0];
}

fn lengthUpToSentinel() usize {
    var buf: [32]u8 = @splat(0);
    return std.mem.sliceTo(buf[0..], 0).len;
}

fn lowByte(n: u32) u8 {
    var value = n;
    const bytes = std.mem.asBytes(&value);
    return bytes[0];
}

fn byteCount(n: u32) usize {
    var value = n;
    const bytes = std.mem.asBytes(&value);
    return bytes.len;
}

fn firstWord() u16 {
    var buf: [8]u8 = @splat(0);
    const words = std.mem.bytesAsSlice(u16, &buf);
    return words[0];
}

fn headerSize() u32 {
    var buf: [8]u8 = @splat(0);
    const header = std.mem.bytesAsValue(Header, &buf);
    return header.size;
}

fn fieldOfCallersBytes(bytes: []u8) *align(1) u32 {
    const header = std.mem.bytesAsValue(Header, bytes);
    return &header.size;
}

fn wordSize() u32 {
    var buf: [16]u8 = @splat(0);
    const headers = std.mem.bytesAsSlice(Header, std.mem.sliceTo(buf[0..], 0));
    return headers[1].flags;
}

fn headerByValue() Header {
    var buf: [16]u8 = @splat(0);
    const headers = std.mem.bytesAsSlice(Header, &buf);
    return headers[1];
}

fn foreignByValue() elf.Sym {
    var buf: [32]u8 = @splat(0);
    const syms = std.mem.bytesAsSlice(elf.Sym, &buf);
    return syms[0];
}

fn foreignField() u64 {
    var buf: [32]u8 = @splat(0);
    const sym = std.mem.bytesAsValue(elf.Sym, &buf);
    return sym.size;
}

fn foreignElementField() u64 {
    var buf: [32]u8 = @splat(0);
    const syms = std.mem.bytesAsSlice(elf.Sym, &buf);
    return syms[0].value;
}

fn restLength(n: u32) !usize {
    var buf: [32]u8 = undefined;
    const text = try std.fmt.bufPrint(&buf, "{d}", .{n});
    const rest = text[1..];
    return rest.len;
}

fn restFirst(n: u32) !u8 {
    var buf: [32]u8 = undefined;
    const text = try std.fmt.bufPrint(&buf, "{d}", .{n});
    return text[1..][0];
}
