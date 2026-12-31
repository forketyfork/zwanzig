// EXPECT: none
const std = @import("std");
const dep = @import("dep");
const Failure = error{ A, B };
const Result = Failure!u8;
const All = Failure || error{C};

fn inferred(n: *u32) !void {
    errdefer n.* = 0;
    return error.A;
}

fn union_(n: *u32) Failure!u8 {
    errdefer n.* = 0;
    return error.A;
}

fn set(n: *u32) Failure {
    errdefer n.* = 0;
    return error.A;
}

fn merged(n: *u32) All {
    errdefer n.* = 0;
    return error.C;
}

fn any(n: *u32) anyerror {
    errdefer n.* = 0;
    return error.A;
}

fn alias(n: *u32) Result {
    errdefer n.* = 0;
    return error.A;
}

fn optionalOfUnion(n: *u32) ?Result {
    errdefer n.* = 0;
    return error.A;
}

fn generic(comptime T: type, n: *u32) T {
    errdefer n.* = 0;
    return undefined;
}

fn unknown(n: *u32) dep.Status {
    errdefer n.* = 0;
    return undefined;
}

fn computed(n: *u32) @TypeOf(inferred(n)) {
    errdefer n.* = 0;
    return error.A;
}

fn noErrorFollows(n: *u32) void {
    errdefer comptime unreachable;
    n.* = 1;
}

fn noErrorFollowsAtRuntime(n: *u32) void {
    errdefer unreachable;
    n.* = 1;
}

test "a test can fail" {
    var n: u32 = 0;
    errdefer n = 1;
    try std.testing.expectEqual(0, n);
}

fn inParentheses(n: *u32) ?(Failure!u8) {
    errdefer n.* = 0;
    return error.A;
}

fn otherSpellings(n: *u32) void {
    errdefer @compileError("no error may follow");
    errdefer @panic("no error may follow");
    errdefer {
        comptime unreachable;
    }
    errdefer (unreachable);
    n.* = 1;
}

// The code of a container runs at compile time and has no return type.
fn withContainer(n: *u32) void {
    const S = struct {
        comptime {
            errdefer unused();
            unused();
        }
        fn unused() void {}
    };
    _ = S;
    n.* = 1;
}
