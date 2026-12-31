//! Compares the interpreter with the compiler: runs each generated function with both, with the
//! same random results, and expects the same trace. `generated` is the output of
//! `cfg-oracle --emit`.

const std = @import("std");
const compat = @import("zwanzig").compat;
const events_mod = @import("events.zig");
const generated = @import("generated");
const generator = @import("generator.zig");
const interpreter = @import("interpreter.zig");

const runs_per_function = 40;

// What the prelude of the generated source uses.

pub const Kind = events_mod.Kind;
pub const Failure = events_mod.Failure;

pub fn event(comptime function: events_mod.Function, number: u32) function.Result() {
    const result = checks.actual.call(function, number);
    if (checks.actual.is_exhausted) stop();
    return result;
}

pub fn random(comptime T: type) T {
    const result = checks.actual.random(T);
    if (checks.actual.is_exhausted) stop();
    return result;
}

/// Ends the run of a function that cannot return. No other way out of a compiled function is the
/// same on all systems, so the next runs start from here, and the stack grows with each stop.
pub fn stop() noreturn {
    checks.finishRun(.stopped);
    runTheRest();
}

const Checks = struct {
    function_index: usize = 0,
    run_index: usize = 0,
    actual: events_mod.Events = undefined,
    expected: events_mod.Events = undefined,
    outcome: interpreter.Outcome = undefined,
    compared: usize = 0,
    stuck: usize = 0,
    arena: std.mem.Allocator = undefined,
    trees: [generated.functions.len]std.zig.Ast = undefined,
    texts: [generated.functions.len][]const u8 = undefined,

    /// Runs the interpreter. False when no function is left.
    fn prepareRun(self: *Checks) !bool {
        while (self.function_index < generated.functions.len) {
            const seed = self.function_index * runs_per_function + self.run_index;
            self.expected = .init(seed);
            self.actual = .init(seed);
            const tree = &self.trees[self.function_index];
            var arena_state: std.heap.ArenaAllocator = .init(std.heap.page_allocator);
            defer arena_state.deinit();
            self.outcome = try interpreter.run(arena_state.allocator(), tree, tree.rootDecls()[0], &self.expected);
            // Nothing can stop the compiled function in a loop without events.
            if (self.outcome != .stuck) return true;
            self.stuck += 1;
            self.nextRun();
        }
        return false;
    }

    fn nextRun(self: *Checks) void {
        self.run_index += 1;
        if (self.run_index < runs_per_function) return;
        self.run_index = 0;
        self.function_index += 1;
    }

    fn finishRun(self: *Checks, outcome: interpreter.Outcome) void {
        const expected = self.expected.recorded();
        const actual = self.actual.recorded();
        if (outcome != self.outcome or !std.mem.eql(u32, expected, actual)) {
            std.debug.print("seed {d}, function {d}, run {d}:\n{s}\ninterpreted ({t}): {any}\ncompiled ({t}): {any}\n", .{
                generated.seed, self.function_index, self.run_index, self.texts[self.function_index], self.outcome, expected, outcome, actual,
            });
            std.process.exit(1);
        }
        self.compared += 1;
        self.nextRun();
    }
};

var checks: Checks = .{};

fn runTheRest() noreturn {
    while (checks.prepareRun() catch |err| std.debug.panic("the interpreter failed: {t}", .{err})) {
        const result = generated.functions[checks.function_index]();
        if (result) |_| {} else |_| {}
        checks.actual.record(events_mod.end);
        checks.finishRun(if (checks.actual.is_exhausted) .stopped else .returned);
    }
    printSummary() catch |err| std.debug.panic("cannot write the summary: {t}", .{err});
    std.process.exit(0);
}

fn printSummary() !void {
    var output: compat.OutputWriter = undefined;
    output.init(compat.defaultContext(), false);
    defer output.deinit();
    try output.writer().print("seed {d}: {d} functions, {d} equal traces, {d} endless runs left out\n", .{
        generated.seed, generated.functions.len, checks.compared, checks.stuck,
    });
    try output.flush();
}

pub fn main() !void {
    var arena_state: std.heap.ArenaAllocator = .init(std.heap.page_allocator);
    const arena = arena_state.allocator();
    for (&checks.trees, &checks.texts, 0..) |*tree, *text, index| {
        const source = try generator.generate(arena, generated.seed, index);
        text.* = source;
        tree.* = try compat.parseAst(arena, source);
    }
    const thread = try std.Thread.spawn(.{ .stack_size = 1 << 30 }, runTheRest, .{});
    thread.join();
}
