// EXPECT: none
const std = @import("std");

const Pair = struct { a: i8, b: i8 };
const Named = struct { name: []const u8, v: i8 };
const Hook = struct { f: *const fn (i8) i8 };

const limit: i8 = 9;
const origin: Pair = .{ .a = 1, .b = 2 };

var counter: i8 = 0;
var other: i8 = 0;

const limit_ptr = &limit;

fn identity(n: i8) i8 {
    return n;
}

fn Make(comptime T: type) type {
    return struct { v: T };
}

fn flat() *const [2]i8 {
    return &.{ 1, 2 };
}

fn nestedAnonymous() *const [2][2]i8 {
    return &.{ .{ 1, 2 }, .{ 3, 4 } };
}

fn nestedExplicit() *const [2][2]i8 {
    return &[_][2]i8{ [_]i8{ 1, 2 }, [_]i8{ 3, 4 } };
}

fn negation() *const [2]i8 {
    return &.{ -1, 2 };
}

fn arithmetic() *const [3]i8 {
    return &.{ 1 + 2, limit + 1, 2 * 3 };
}

fn constFieldRead() *const [2]i8 {
    return &.{ origin.a, origin.b };
}

fn structElements() *const [2]Pair {
    return &.{ .{ .a = 1, .b = 2 }, .{ .a = 3, .b = 4 } };
}

fn mixedStructElements() *const [2]Pair {
    return &.{ Pair{ .a = 1, .b = 2 }, .{ .a = 3, .b = 4 } };
}

fn stringElements() *const [1]Named {
    return &.{.{ .name = "a", .v = 1 }};
}

fn functionElements() *const [1]Hook {
    return &.{.{ .f = identity }};
}

fn addressOfGlobalVars() *const [2]*const i8 {
    return &.{ &counter, &other };
}

fn addressOfLiteral() *const [1]*const Pair {
    return &.{&Pair{ .a = 1, .b = 2 }};
}

fn sizes() *const [2]usize {
    return &.{ @sizeOf(i8), @sizeOf(u32) };
}

fn casts() *const [2]u8 {
    return &.{ @intCast(7), @as(u8, 3) };
}

fn comptimeParameter(comptime n: i8) *const [2]i8 {
    return &.{ n, 2 };
}

fn comptimeVar() *const [2]i8 {
    comptime var n: i8 = 1;
    comptime {
        n += 1;
    }
    return &.{ n, 2 };
}

fn typeQueryOnly(n: u8) *const [1]usize {
    return &.{@sizeOf(@TypeOf(n))};
}

fn comptimeCall() *const [2]i8 {
    return &.{ comptime identity(1), 2 };
}

fn comptimeBlock() *const [1]i8 {
    return &.{comptime blk: {
        break :blk identity(2);
    }};
}

fn importedConstant() *const [1]f64 {
    return &.{std.math.pi};
}

fn literalBranch() *const [1]i8 {
    return &.{if (true) 1 else 2};
}

fn literalOptional() *const [1]i8 {
    return &.{@as(?i8, null) orelse 3};
}

fn constantArrayLength() *const [1]usize {
    const items = [_]u8{ 1, 2, 3 };
    return &.{items.len};
}

fn emptyArray() *const [0]i8 {
    return &.{};
}

fn loadThroughConstAddress() *const [1]i8 {
    return &.{(&limit).*};
}

fn loadThroughConstPointer() *const [1]i8 {
    return &.{limit_ptr.*};
}

fn compileTimeCall() *const [1]i8 {
    return &.{@call(.compile_time, identity, .{1})};
}

fn typeFunctionCalls() *const [2]type {
    return &.{ Make(u8), std.ArrayList(u8) };
}

fn tupleCapture() *const [1]i8 {
    inline for (.{ 1, 2 }) |v| {
        return &.{v};
    }
    unreachable;
}

fn stringTupleCapture() *const [1]usize {
    inline for (.{ "a", "bc" }) |name| {
        return &.{name.len};
    }
    unreachable;
}

