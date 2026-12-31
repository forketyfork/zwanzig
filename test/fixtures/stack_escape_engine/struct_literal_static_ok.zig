// EXPECT: none
const std = @import("std");

const Pair = struct { a: i8, b: i8 };
const Wrap = struct { p: *const Pair };
const Tagged = struct { name: []const u8, pair: Pair };

const limit: i8 = 9;

var counter: i8 = 0;
var globals = [_]i8{ 1, 2 };

const Handle = struct { p: *const i8 };
const Vtable = struct { alloc: *const fn (i8) i8, free: *const fn (i8) void };
const Allocator = struct { vtable: *const Vtable, tag: i8 };
const TypeBox = struct { T: type, n: i8 };

const constants = [_]i8{ 1, 2 };

fn identity(n: i8) i8 {
    return n;
}

fn discard(_: i8) void {}

fn makeBox(comptime T: type) type {
    return struct { v: T };
}

fn Make(comptime T: type) type {
    return struct { v: T };
}

fn literalPtr() *const Pair {
    return &Pair{ .a = 1, .b = 2 };
}

fn anonymousLiteralPtr() *const Pair {
    return &.{ .a = 1, .b = 2 };
}

fn negatedField() *const Pair {
    return &.{ .a = -1, .b = limit };
}

fn nestedAggregate() *const Tagged {
    return &.{ .name = "pair", .pair = .{ .a = 1, .b = 2 } };
}

fn nestedAddress() *const Wrap {
    return &Wrap{ .p = &Pair{ .a = 1, .b = 2 } };
}

fn comptimeParameterField(comptime n: i8) *const Pair {
    return &.{ .a = n, .b = 2 };
}

fn emptyLiteral() *const struct {} {
    return &.{};
}

fn addressOfGlobalVar() *const Handle {
    return &.{ .p = &counter };
}

fn comptimeVarField() *const Pair {
    comptime var n: i8 = 1;
    comptime {
        n += 1;
    }
    return &.{ .a = n, .b = 2 };
}

fn typeQueryOnly(n: u8) *const struct { size: usize } {
    return &.{ .size = @sizeOf(@TypeOf(n)) };
}

fn vtableOfFunctions() *const Vtable {
    return &.{ .alloc = identity, .free = discard };
}

fn nestedVtable() *const Allocator {
    return &.{ .vtable = &.{ .alloc = identity, .free = discard }, .tag = 1 };
}

fn compileTimeCall() *const Pair {
    return &.{ .a = comptime identity(1), .b = 2 };
}

fn compileTimeCallByBuiltin() *const Pair {
    return &.{ .a = @call(.compile_time, identity, .{1}), .b = 2 };
}

fn typeFunctionCall() *const TypeBox {
    return &.{ .T = Make(u8), .n = 1 };
}

fn importedTypeFunctionCall() *const TypeBox {
    return &.{ .T = std.ArrayList(u8), .n = 1 };
}

fn lowercaseTypeFunctionCall() *const TypeBox {
    return &.{ .T = makeBox(u8), .n = 1 };
}

fn aliasOfTypeFunction() *const TypeBox {
    const Local = Make;
    return &.{ .T = Local(u8), .n = 1 };
}

fn tupleCapture() *const Pair {
    inline for (.{ 1, 2 }) |v| {
        return &.{ .a = v, .b = 2 };
    }
    unreachable;
}

fn constantArrayCapture() *const Pair {
    inline for (constants) |v| {
        return &.{ .a = v, .b = 2 };
    }
    unreachable;
}

fn localConstantArrayCapture() *const Pair {
    const local = [_]i8{ 1, 2 };
    inline for (local) |v| {
        return &.{ .a = v, .b = 2 };
    }
    unreachable;
}

fn captureExpressions() *const Pair {
    inline for (.{ 1, 2 }) |v| {
        return &.{ .a = v + 1, .b = -v };
    }
    unreachable;
}

fn indexCapture() *const Pair {
    inline for (.{ 1, 2 }, 0..) |_, i| {
        return &.{ .a = i, .b = 2 };
    }
    unreachable;
}

fn nestedInlineCaptures() *const Pair {
    inline for (.{ 1, 2 }) |v| {
        inline for (.{ 3, 4 }) |w| {
            return &.{ .a = v, .b = w };
        }
    }
    unreachable;
}

fn pointerCaptureOfGlobal() *const Handle {
    inline for (&globals) |*v| {
        return &.{ .p = v };
    }
    unreachable;
}

fn valueOverConstantAddress() *const Pair {
    inline for (&constants) |v| {
        return &.{ .a = v, .b = 2 };
    }
    unreachable;
}

