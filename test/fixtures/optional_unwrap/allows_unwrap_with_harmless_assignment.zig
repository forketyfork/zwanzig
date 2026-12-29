// An assignment voids a null check only when it can give the optional a new value before the unwrap.
// EXPECT: none
const std = @import("std");

const Box = struct { value: ?u8, other: ?u8 };

fn next() ?u8 {
    return null;
}

fn valueThatCannotBeNull(p: ?u8) u8 {
    var x = p;
    if (x == null) return 0;
    x = 5;
    return x.?;
}

fn valueThatCannotBeNullAfterExpect(p: ?u8) !u8 {
    var x = p;
    try std.testing.expect(x != null);
    x = 5;
    return x.?;
}

fn tryAfterEarlyReturn(p: ?u8) !u8 {
    var x = p;
    if (x == null) return 0;
    x = try std.fmt.parseInt(u8, "1", 10);
    return x.?;
}

fn orelseExitAfterExpect(p: ?u8) !u8 {
    var x = p;
    try std.testing.expect(x != null);
    x = next() orelse return 0;
    return x.?;
}

fn assignmentAfterTheUnwrap(p: ?u8) u8 {
    var x = p;
    if (x == null) return 0;
    const result = x.?;
    x = next();
    return result;
}

fn assignmentFromTheUnwrap(p: ?u8) ?u8 {
    var x = p;
    if (x != null) x = x.? +% 1;
    return x;
}

fn assignmentToThePayload(p: ?u8) !u8 {
    var x = p;
    try std.testing.expect(x != null);
    x.? = 7;
    return x.?;
}

fn assignmentThroughThePointer(p: ?*u8) !u8 {
    try std.testing.expect(p != null);
    p.?.* = 7;
    return p.?.*;
}

fn assignmentToAnotherField(box: *Box) !u8 {
    try std.testing.expect(box.value != null);
    box.other = null;
    return box.value.?;
}

fn assignmentToAnotherFieldAfterEarlyReturn(box: *Box) u8 {
    if (box.value == null) return 0;
    box.other = next();
    return box.value.?;
}

fn checkedAgainInEachIteration(p: ?u8, count: usize) u8 {
    var x = p;
    var sum: u8 = 0;
    for (0..count) |_| {
        if (x == null) break;
        sum +%= x.?;
        x = next();
    }
    return sum;
}

fn literalAssignedToField(box: *Box) u8 {
    if (box.value == null) return 0;
    box.value = 5;
    return box.value.?;
}

fn flagAndAssignmentFromTheUnwrap(p: ?u8) ?u8 {
    var x = p;
    const present = x != null;
    if (present) x = x.? +% 1;
    return x;
}

fn tryThenAssignmentFromTheUnwrap(p: ?u8) !?u8 {
    var x = p;
    x = try std.fmt.parseInt(u8, "1", 10);
    x = x.? +% 1;
    return x;
}

fn resetInHandlerThatReturns(box: *Box) !u8 {
    box.value = try std.fmt.parseInt(u8, "1", 10);
    box.other = std.fmt.parseInt(u8, "x", 10) catch |err| {
        box.value = null;
        return err;
    };
    return box.value.?;
}

fn resetInBranchThatReturns(p: ?u8, stop: bool) u8 {
    var x = p;
    if (x == null) return 0;
    if (stop) {
        x = null;
        return 1;
    }
    return x.?;
}

fn pick(value: u8) ?u8 {
    return value;
}

fn orelseExitThenUnwrapInNestedBlock(p: ?u8, more: bool) ?u8 {
    var x = p;
    while (true) {
        if (x == null) {
            x = next() orelse return null;
            continue;
        }
        x = next() orelse return null;
        if (more) {
            if (pick(x.?)) |other| x = other;
            return x;
        }
    }
}
