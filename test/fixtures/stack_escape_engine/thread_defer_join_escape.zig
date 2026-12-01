const std = @import("std");

fn worker(counter: *u32) void {
    counter.* += 1;
}

fn check(counter: u32) !void {
    if (counter > 100) return error.TooMany;
}

// The `try` can leave the function before the `defer` is reached.
fn exitBeforeDefer() !void {
    var counter: u32 = 0;
    const thread = try std.Thread.spawn(.{}, worker, .{&counter});
    try check(counter);
    defer thread.join();
}

// An `errdefer` runs on error exits only.
fn joinOnErrorOnly() !void {
    var counter: u32 = 0;
    const thread = try std.Thread.spawn(.{}, worker, .{&counter});
    errdefer thread.join();
    try check(counter);
}

fn deferredDetach() !void {
    var counter: u32 = 0;
    const thread = try std.Thread.spawn(.{}, worker, .{&counter});
    defer thread.detach();
}

// The join in the `defer` body runs on some exits only.
fn conditionalJoinInDefer(wait: bool) !void {
    var counter: u32 = 0;
    const thread = try std.Thread.spawn(.{}, worker, .{&counter});
    defer {
        if (wait) thread.join();
    }
}

// A labeled `defer` block can skip its join with `break`.
fn labeledDeferBlockSkipsJoin(skip: bool) !void {
    var counter: u32 = 0;
    const thread = try std.Thread.spawn(.{}, worker, .{&counter});
    defer cleanup: {
        if (skip) break :cleanup;
        thread.join();
    }
}

// The handler of a `catch` runs only when its operand fails.
fn joinInCatchHandler(result: anyerror!void) !void {
    var counter: u32 = 0;
    const thread = try std.Thread.spawn(.{}, worker, .{&counter});
    defer result catch thread.join();
}

// The `defer` joins the thread that the handle holds on scope exit, not the one spawned here.
fn reassignedHandle(other: std.Thread) !void {
    var counter: u32 = 0;
    var thread = try std.Thread.spawn(.{}, worker, .{&counter});
    defer thread.join();
    thread = other;
}

// A deferred `detach()` withholds the guarantee for a `var` handle too.
fn deferredDetachOnVarHandle() !void {
    var counter: u32 = 0;
    var thread = try std.Thread.spawn(.{}, worker, .{&counter});
    defer thread.detach();
    thread.join();
}

// EXPECT: line=14 rule=stack-escape-engine severity=error message=Stack-backed value escapes via thread
// EXPECT: line=22 rule=stack-escape-engine severity=error message=Stack-backed value escapes via thread
// EXPECT: line=29 rule=stack-escape-engine severity=error message=Stack-backed value escapes via thread
// EXPECT: line=36 rule=stack-escape-engine severity=error message=Stack-backed value escapes via thread
// EXPECT: line=45 rule=stack-escape-engine severity=error message=Stack-backed value escapes via thread
// EXPECT: line=55 rule=stack-escape-engine severity=error message=Stack-backed value escapes via thread
// EXPECT: line=62 rule=stack-escape-engine severity=error message=Stack-backed value escapes via thread
// EXPECT: line=70 rule=stack-escape-engine severity=error message=Stack-backed value escapes via thread
