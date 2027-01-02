//! Checks the control-flow graphs against runs of the same code. For random functions, it
//! compares the pairs of events that follow each other in a run with the paths of the graph.
//!
//! A pair that a run has and the graph does not have is a defect of the graph builder. A pair
//! that only the graph has is a hint at most: a rare path may not have run, and the graph does
//! not know which conditions exclude each other.

const std = @import("std");
const zwanzig = @import("zwanzig");
const compat = zwanzig.compat;
const events = @import("events.zig");
const generator = @import("generator.zig");
const interpreter = @import("interpreter.zig");
const Pairs = @import("pairs.zig").Pairs;
const eventCount = @import("pairs.zig").eventCount;

const usage =
    \\Usage: cfg-oracle [options]
    \\  --seed <n>        the seed of the random functions (default: 1)
    \\  --functions <n>   how many functions to check (default: 1000)
    \\  --function <n>    check only this function of the seed
    \\  --file <path>     check the last function of a file, for example a reduced one
    \\  --runs <n>        how many times each function runs (default: 200)
    \\  --extra           also print the pairs that only the graph has
    \\  --emit <path>     write the functions as a program for compiled_check.zig, and stop
    \\
;

const Options = struct {
    seed: u64 = 1,
    functions: u64 = 1000,
    function: ?u64 = null,
    file: ?[]const u8 = null,
    runs: u64 = 200,
    extra: bool = false,
    emit: ?[]const u8 = null,
};

pub const main = compat.programMain(run);

fn run(allocator: std.mem.Allocator, args: []const []const u8) anyerror!void {
    const options = parseOptions(args[1..]) catch {
        std.debug.print(usage, .{});
        std.process.exit(2);
    };
    if (options.emit) |path| return emit(allocator, options, path);

    var arena_state: std.heap.ArenaAllocator = .init(allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var report: Report = .{};
    if (options.file) |path| {
        const text = try compat.readFileAlloc(compat.defaultContext(), allocator, path, 1024 * 1024);
        defer allocator.free(text);
        try check(arena, options, .{ .index = null, .text = text }, &report);
    } else {
        const first = options.function orelse 0;
        const end = if (options.function) |index| index + 1 else options.functions;
        for (first..end) |index| {
            _ = arena_state.reset(.retain_capacity);
            const text = try generator.generate(arena, options.seed, index);
            try check(arena, options, .{ .index = index, .text = text }, &report);
        }
    }

    // A test step shows what a program writes to stderr, also when it succeeds.
    var output: compat.OutputWriter = undefined;
    output.init(compat.defaultContext(), report.wrong_functions != 0);
    defer output.deinit();
    try output.writer().print("seed {d}: {d} functions, {d} of them with a wrong graph, {d} pairs missing, {d} pairs only in the graph\n", .{
        options.seed, report.functions, report.wrong_functions, report.missing_pairs, report.extra_pairs,
    });
    try output.flush();
    if (report.wrong_functions != 0) std.process.exit(1);
}

fn parseOptions(args: []const []const u8) !Options {
    var options: Options = .{};
    var index: usize = 0;
    while (index < args.len) : (index += 1) {
        const Flag = enum { @"--seed", @"--functions", @"--function", @"--file", @"--runs", @"--extra", @"--emit" };
        const flag = std.meta.stringToEnum(Flag, args[index]) orelse return error.InvalidArguments;
        if (flag == .@"--extra") {
            options.extra = true;
            continue;
        }
        index += 1;
        if (index == args.len) return error.InvalidArguments;
        const value = args[index];
        switch (flag) {
            .@"--seed" => options.seed = try std.fmt.parseInt(u64, value, 10),
            .@"--functions" => options.functions = try std.fmt.parseInt(u64, value, 10),
            .@"--function" => options.function = try std.fmt.parseInt(u64, value, 10),
            .@"--file" => options.file = value,
            .@"--runs" => options.runs = try std.fmt.parseInt(u64, value, 10),
            .@"--extra" => unreachable,
            .@"--emit" => options.emit = value,
        }
    }
    return options;
}

const Report = struct {
    functions: usize = 0,
    wrong_functions: usize = 0,
    missing_pairs: usize = 0,
    extra_pairs: usize = 0,
};

const Subject = struct {
    /// The number of a generated function.
    index: ?u64,
    text: []const u8,
};

fn check(arena: std.mem.Allocator, options: Options, subject: Subject, report: *Report) !void {
    const code = try std.mem.concatWithSentinel(arena, u8, &.{ generator.prelude, "\n", subject.text }, 0);
    var source = zwanzig.Source.init(arena, "generated.zig", code);
    defer source.deinit();
    const tree = try source.ast();
    if (tree.errors.len != 0) return error.InvalidSource;
    const declarations = tree.rootDecls();
    const function = declarations[declarations.len - 1];

    const event_count = eventCount(tree);
    var seen: Pairs = try .init(arena, event_count);
    var run_arena: std.heap.ArenaAllocator = .init(arena);
    for (0..options.runs) |run_seed| {
        _ = run_arena.reset(.retain_capacity);
        var run_events: events.Events = .init(run_seed);
        _ = try interpreter.run(run_arena.allocator(), tree, function, &run_events);
        seen.addTrace(run_events.recorded());
    }

    var builder: zwanzig.cfg.CfgBuilder = .init(arena);
    var cfg = (try builder.buildFromFn(&source, @enumFromInt(@intFromEnum(function)))) orelse return error.NoGraph;
    defer cfg.deinit();
    if (!try isAcyclicWithoutBackEdges(arena, &cfg)) {
        std.debug.print("{s}\n", .{subject.text});
        return error.CycleWithoutBackEdge;
    }
    var graph: Pairs = try .init(arena, event_count);
    try graph.addGraph(arena, tree, &cfg);

    const missing = try seen.without(arena, &graph);
    var extra: std.ArrayList([2]u32) = .empty;
    for (try graph.without(arena, &seen)) |pair| {
        if (seen.has(pair[0])) try extra.append(arena, pair);
    }
    report.functions += 1;
    report.missing_pairs += missing.len;
    report.extra_pairs += extra.items.len;
    if (missing.len != 0) report.wrong_functions += 1;
    if (missing.len == 0 and !(options.extra and extra.items.len != 0)) return;

    if (subject.index) |index| std.debug.print("seed {d}, function {d}:\n", .{ options.seed, index });
    std.debug.print("{s}\n", .{subject.text});
    for (missing) |pair| std.debug.print("missing in the graph: {d} -> {d}\n", .{ pair[0], pair[1] });
    if (options.extra) for (extra.items) |pair| std.debug.print("only in the graph: {d} -> {d}\n", .{ pair[0], pair[1] });
    std.debug.print("\n", .{});
}

/// The analysis engine widens its states only on the `loop_back` edges, so each cycle needs one.
/// Otherwise, the analysis of the cycle ends only at a limit.
fn isAcyclicWithoutBackEdges(arena: std.mem.Allocator, cfg: *const zwanzig.cfg.Cfg) !bool {
    const incoming = try arena.alloc(usize, cfg.nodes.items.len);
    @memset(incoming, 0);
    for (cfg.edges.items) |edge| {
        if (edge.kind != .loop_back) incoming[zwanzig.ids.cfgIndex(edge.to)] += 1;
    }
    var pending: std.ArrayList(usize) = .empty;
    for (incoming, 0..) |count, node| if (count == 0) try pending.append(arena, node);
    var removed: usize = 0;
    while (pending.pop()) |node| {
        removed += 1;
        for (cfg.edges.items) |edge| {
            if (edge.kind == .loop_back or zwanzig.ids.cfgIndex(edge.from) != node) continue;
            const target = zwanzig.ids.cfgIndex(edge.to);
            incoming[target] -= 1;
            if (incoming[target] == 0) try pending.append(arena, target);
        }
    }
    return removed == cfg.nodes.items.len;
}

/// Writes the functions with the prelude and a table of them.
fn emit(allocator: std.mem.Allocator, options: Options, path: []const u8) !void {
    var arena_state: std.heap.ArenaAllocator = .init(allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var text: std.ArrayList(u8) = .empty;
    try text.appendSlice(arena, generator.prelude);
    for (0..options.functions) |index| {
        try text.append(arena, '\n');
        try text.appendSlice(arena, try generator.generate(arena, options.seed, index));
    }
    try text.appendSlice(arena, try std.fmt.allocPrint(arena, "\npub const seed = {d};\npub const functions = [_]*const fn () Failure!u32{{", .{options.seed}));
    for (0..options.functions) |index| try text.appendSlice(arena, try std.fmt.allocPrint(arena, " function{d},", .{index}));
    try text.appendSlice(arena, " };\n");
    try compat.writeFile(compat.defaultContext(), path, text.items);
}
