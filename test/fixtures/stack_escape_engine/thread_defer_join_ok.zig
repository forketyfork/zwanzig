const std = @import("std");

fn worker(counter: *u32) void {
    counter.* += 1;
}

fn check(counter: u32) !void {
    if (counter > 100) return error.TooMany;
}

fn joinOnEveryExit() !void {
    var counter: u32 = 0;
    const thread = try std.Thread.spawn(.{}, worker, .{&counter});
    defer thread.join();
}

fn joinBeforeFallibleWork() !void {
    var counter: u32 = 0;
    const thread = try std.Thread.spawn(.{}, worker, .{&counter});
    defer thread.join();
    try check(counter);
    try check(counter + 1);
}

fn joinInDeferBlock() !void {
    var counter: u32 = 0;
    var done = false;
    const thread = try std.Thread.spawn(.{}, worker, .{&counter});
    defer {
        thread.join();
        done = true;
    }
    try check(counter);
}

fn joinOnEveryBranch(early: bool) !void {
    var counter: u32 = 0;
    const thread = try std.Thread.spawn(.{}, worker, .{&counter});
    defer thread.join();
    if (early) return;
    try check(counter);
}

// EXPECT: none
