// The result of a standard library function that returns a view of its argument points
// into that argument, so returning it returns a pointer into the local it was made from.
const std = @import("std");
const fmt = std.fmt;
const bufPrint = @import("std").fmt.bufPrint;

const Named = struct { text: []const u8 };

fn direct(n: u32) ![]const u8 {
    var buf: [32]u8 = undefined;
    return try std.fmt.bufPrint(&buf, "{d}", .{n});
}

fn viaLocal(n: u32) ![]const u8 {
    var buf: [32]u8 = undefined;
    const text = try std.fmt.bufPrint(&buf, "{d}", .{n});
    return text;
}

fn inStructLiteral(n: u32) !Named {
    var buf: [32]u8 = undefined;
    return .{ .text = try std.fmt.bufPrint(&buf, "{d}", .{n}) };
}

fn viaNamespaceAlias(n: u32) ![]const u8 {
    var buf: [32]u8 = undefined;
    return try fmt.bufPrint(&buf, "{d}", .{n});
}

fn viaLocalNamespaceAlias() []const u8 {
    const mem = std.mem;
    var buf: [32]u8 = @splat(0);
    return mem.sliceTo(&buf, 0);
}

fn viaFunctionAlias(n: u32) ![]const u8 {
    var buf: [32]u8 = undefined;
    return try bufPrint(&buf, "{d}", .{n});
}

fn terminated(n: u32) ![:0]const u8 {
    var buf: [32]u8 = undefined;
    return try std.fmt.bufPrintSentinel(&buf, "{d}", .{n}, 0);
}

fn upToSentinel() []const u8 {
    var buf: [32]u8 = @splat(0);
    return std.mem.sliceTo(&buf, 0);
}

fn spanned() []const u8 {
    var buf: [32:0]u8 = @splat(0);
    const ptr: [*:0]const u8 = &buf;
    return std.mem.span(ptr);
}

fn viewOfView(n: u32) ![]const u8 {
    var buf: [32]u8 = undefined;
    return std.mem.trim(u8, try std.fmt.bufPrint(&buf, " {d} ", .{n}), " ");
}

fn trimmedLocal(n: u32) ![]const u8 {
    var buf: [32]u8 = undefined;
    const text = try std.fmt.bufPrint(&buf, " {d} ", .{n});
    const trimmed = std.mem.trimEnd(u8, text, " ");
    return trimmed;
}

fn bytesOfValue(n: u32) []const u8 {
    var value = n;
    return std.mem.asBytes(&value);
}

fn bytesOfSlice() []const u8 {
    var words: [4]u16 = @splat(0);
    return std.mem.sliceAsBytes(words[0..]);
}

fn wordsOfBytes() []align(1) const u16 {
    var buf: [8]u8 = @splat(0);
    return std.mem.bytesAsSlice(u16, &buf);
}

fn valueOfBytes() *align(1) const u32 {
    var buf: [4]u8 = @splat(0);
    return std.mem.bytesAsValue(u32, &buf);
}

fn lowered(name: []const u8) []const u8 {
    var buf: [64]u8 = undefined;
    return std.ascii.lowerString(&buf, name);
}

fn baseName(n: u32) ![]const u8 {
    var buf: [64]u8 = undefined;
    return std.fs.path.basename(try std.fmt.bufPrint(&buf, "dir/{d}", .{n}));
}

fn pointerOfView(n: u32) ![*]const u8 {
    var buf: [32]u8 = undefined;
    const text = try std.fmt.bufPrint(&buf, "{d}", .{n});
    return text.ptr;
}

fn subSliceOfView(n: u32) ![]const u8 {
    var buf: [32]u8 = undefined;
    const text = try std.fmt.bufPrint(&buf, "{d}", .{n});
    return text[1..];
}

const Header = extern struct { size: u32, flags: u16, kind: u16 };

fn fieldOfLocalBytes() *align(1) u32 {
    var buf: [8]u8 = @splat(0);
    const header = std.mem.bytesAsValue(Header, &buf);
    return &header.size;
}

fn withFallback(n: u32) []const u8 {
    var buf: [32]u8 = undefined;
    const text = std.fmt.bufPrint(&buf, "{d}", .{n}) catch "?";
    return text;
}

const Entry = extern struct { name: [*]const u8, len: usize };

fn pointerHeldByBytes() [*]const u8 {
    var buf: [16]u8 = @splat(0);
    const entry = std.mem.bytesAsValue(Entry, &buf);
    return entry.name;
}

fn elementThatIsSlice() []const u8 {
    var names: [2][]const u8 = .{ "a", "b" };
    const rest = std.mem.trim([]const u8, names[0..], &.{""});
    return rest[0];
}

// EXPECT: line=11 rule=stack-escape-engine severity=error message=Stack-backed value escapes via return value, origin at 11:33.
// EXPECT: line=17 rule=stack-escape-engine severity=error message=Stack-backed value escapes via return value, origin at 16:39.
// EXPECT: line=22 rule=stack-escape-engine severity=error message=Stack-backed value escapes via return value, origin at 22:44.
// EXPECT: line=27 rule=stack-escape-engine severity=error message=Stack-backed value escapes via return value, origin at 27:29.
// EXPECT: line=33 rule=stack-escape-engine severity=error message=Stack-backed value escapes via return value, origin at 33:24.
// EXPECT: line=38 rule=stack-escape-engine severity=error message=Stack-backed value escapes via return value, origin at 38:25.
// EXPECT: line=43 rule=stack-escape-engine severity=error message=Stack-backed value escapes via return value, origin at 43:41.
// EXPECT: line=48 rule=stack-escape-engine severity=error message=Stack-backed value escapes via return value, origin at 48:28.
// EXPECT: line=54 rule=stack-escape-engine severity=error message=Stack-backed value escapes via return value, origin at 53:32.
// EXPECT: line=59 rule=stack-escape-engine severity=error message=Stack-backed value escapes via return value, origin at 59:50.
// EXPECT: line=66 rule=stack-escape-engine severity=error message=Stack-backed value escapes via return value, origin at 64:39.
// EXPECT: line=71 rule=stack-escape-engine severity=error message=Stack-backed value escapes via return value, origin at 71:28.
// EXPECT: line=76 rule=stack-escape-engine severity=error message=Stack-backed value escapes via return value, origin at 75:9.
// EXPECT: line=81 rule=stack-escape-engine severity=error message=Stack-backed value escapes via return value, origin at 81:38.
// EXPECT: line=86 rule=stack-escape-engine severity=error message=Stack-backed value escapes via return value, origin at 86:38.
// EXPECT: line=91 rule=stack-escape-engine severity=error message=Stack-backed value escapes via return value, origin at 91:34.
// EXPECT: line=96 rule=stack-escape-engine severity=error message=Stack-backed value escapes via return value, origin at 96:54.
// EXPECT: line=102 rule=stack-escape-engine severity=error message=Stack-backed value escapes via return value, origin at 101:39.
// EXPECT: line=108 rule=stack-escape-engine severity=error message=Stack-backed value escapes via return value, origin at 107:39.
// EXPECT: line=116 rule=stack-escape-engine severity=error message=Stack-backed value escapes via return value, origin at 116:12.
// EXPECT: line=122 rule=stack-escape-engine severity=error message=Stack-backed value escapes via return value, origin at 121:35.
// EXPECT: line=130 rule=stack-escape-engine severity=error message=Stack-backed value escapes via return value, origin at 129:47.
// EXPECT: line=136 rule=stack-escape-engine severity=error message=Stack-backed value escapes via return value, origin at 134:9.
