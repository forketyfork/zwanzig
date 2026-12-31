//! The guard of a recursive resolver whose questions can lead back to themselves.
//!
//! Zwanzig analyzes code that does not compile, so a declaration can refer to itself through
//! any number of others: `const a: b.T = undefined; const b: a.T = undefined;`. A resolver that
//! follows declarations therefore enters every question here before it answers it. A question
//! that is already open, or that is nested too deeply, has the answer "unknown".

const std = @import("std");

/// The questions that are open, innermost first. Its frames live on the call stack of the
/// resolver, so entering a question cannot fail for any other reason than the two above.
///
/// `max_depth` bounds the native stack that the resolver uses. `Question` must have a value
/// that `std.meta.eql` compares.
pub fn ResolutionStack(comptime Question: type, comptime max_depth: u32) type {
    return struct {
        innermost: ?*const Frame = null,

        const Self = @This();

        pub const Frame = struct {
            question: Question,
            outer: ?*const Frame,
            depth: u32,
        };

        /// Opens `question`, or returns false when its answer is unknown. After true, the caller
        /// must `leave` the same frame before the frame goes out of scope.
        pub fn enter(self: *Self, frame: *Frame, question: Question) bool {
            const depth = if (self.innermost) |innermost| innermost.depth + 1 else 1;
            if (depth > max_depth) return false;
            var open = self.innermost;
            while (open) |other| : (open = other.outer) {
                if (std.meta.eql(other.question, question)) return false;
            }
            frame.* = .{ .question = question, .outer = self.innermost, .depth = depth };
            self.innermost = frame;
            return true;
        }

        pub fn leave(self: *Self, frame: *const Frame) void {
            std.debug.assert(self.innermost == frame);
            self.innermost = frame.outer;
        }
    };
}

const TestStack = ResolutionStack(u32, 4);

/// Follows `next[node]` until a node that points to `end`; null when there is no such node.
fn testFollow(stack: *TestStack, next: []const u32, node: u32, end: u32) ?u32 {
    if (node == end) return node;
    var frame: TestStack.Frame = undefined;
    if (!stack.enter(&frame, node)) return null;
    defer stack.leave(&frame);
    return testFollow(stack, next, next[node], end);
}

test "a question that leads back to itself is unknown" {
    var stack: TestStack = .{};
    try std.testing.expectEqual(null, testFollow(&stack, &.{0}, 0, 9));
    try std.testing.expectEqual(null, testFollow(&stack, &.{ 1, 2, 0 }, 1, 9));
    try std.testing.expectEqual(null, stack.innermost);
}

test "a question that is closed can be asked again" {
    var stack: TestStack = .{};
    for (0..2) |_| try std.testing.expectEqual(9, testFollow(&stack, &.{ 1, 2, 9 }, 0, 9));
}

test "a question that is nested deeper than the limit is unknown" {
    var stack: TestStack = .{};
    try std.testing.expectEqual(9, testFollow(&stack, &.{ 1, 2, 3, 9 }, 0, 9));
    try std.testing.expectEqual(null, testFollow(&stack, &.{ 1, 2, 3, 4, 9 }, 0, 9));
    try std.testing.expectEqual(null, stack.innermost);
}
