// Tests that an unwrap to the left of an operator or a call parenthesis is reported
// when no guard precedes the statement.
// EXPECT: line=13 rule=optional-unwrap message=forced optional unwrap
// EXPECT: line=17 rule=optional-unwrap message=forced optional unwrap
const std = @import("std");

const Counter = struct {
    value: ?i64 = null,
};

fn unguarded(counter: *Counter) void {
    std.log.info("update", .{});
    counter.value.? -= 1;
}

fn unguardedCall(list: *?std.ArrayList(u8)) void {
    list.*.?.clearRetainingCapacity();
}
