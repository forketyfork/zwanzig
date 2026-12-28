// Tests that a guard before the statement also covers an unwrap that sits to the
// left of the operator or the call parenthesis of that statement.
// EXPECT: none
const std = @import("std");

const Namespace = struct {
    empty_at: ?i64 = null,
    queue: ?Queue = null,
};

const Queue = struct {
    len: usize = 0,

    fn clear(self: *Queue) void {
        self.len = 0;
    }
};

fn compoundAssignment(ns: *Namespace) !void {
    try std.testing.expect(ns.empty_at != null);
    ns.empty_at.? -= 6_000;
}

fn assignment(initial: ?i64) !void {
    var value = initial;
    try std.testing.expect(value != null);
    value.? = 6;
}

fn debugAssertion(ns: *Namespace) void {
    std.debug.assert(ns.empty_at != null);
    ns.empty_at.? += 1;
}

fn methodCall(ns: *Namespace) !void {
    try std.testing.expect(ns.queue != null);
    ns.queue.?.clear();
}
