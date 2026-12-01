//! Shared engine runs for checkers that scan an exploded graph.
//!
//! The exploded graph of a function depends only on the engine inputs (CFG, type context,
//! config, limits), never on the checker that reads it. Checkers that use the same inputs
//! therefore register a `Scan` and let `runScans` explore each function once and hand the
//! finished graph to every checker in turn.

const std = @import("std");
const checker_mod = @import("../checker.zig");
const Checker = checker_mod.Checker;
const CheckerContext = checker_mod.CheckerContext;
const CheckerError = checker_mod.CheckerError;
const Diagnostic = checker_mod.Diagnostic;
const Source = @import("../source.zig").Source;
const ids = @import("../ids.zig");
const engine_mod = @import("../engine.zig");
const AnalysisEngine = engine_mod.AnalysisEngine;

pub const Profile = checker_mod.EngineScanProfile;
pub const Run = checker_mod.EngineRun;
pub const Scan = checker_mod.EngineScan;

/// Per-file state for checkers that keep none.
pub const NoState = struct {
    pub fn init(_: std.mem.Allocator) NoState {
        return .{};
    }

    pub fn deinit(_: *NoState) void {}
};

/// Builds a `Scan` for a checker whose per-file state is `State` (with `init(allocator)` and
/// `deinit()`), and whose per-function work is `scan_function`.
pub fn scanOf(
    comptime State: type,
    comptime profile: Profile,
    comptime include_tests: bool,
    comptime scan_function: fn (
        state: *State,
        src: *Source,
        allocator: std.mem.Allocator,
        diagnostics: *std.ArrayList(Diagnostic),
        context: CheckerContext,
        fn_node: ids.AstNodeId,
        run: Run,
    ) CheckerError!void,
    comptime finish_file: ?fn (
        state: *State,
        src: *Source,
        allocator: std.mem.Allocator,
        diagnostics: *std.ArrayList(Diagnostic),
    ) CheckerError!void,
) Scan {
    const Adapter = struct {
        fn createState(allocator: std.mem.Allocator) std.mem.Allocator.Error!*anyopaque {
            const state = try allocator.create(State);
            state.* = State.init(allocator);
            return state;
        }

        fn destroyState(state: *anyopaque, allocator: std.mem.Allocator) void {
            const typed_state: *State = @ptrCast(@alignCast(state));
            typed_state.deinit();
            allocator.destroy(typed_state);
        }

        fn scan(
            state: *anyopaque,
            src: *Source,
            allocator: std.mem.Allocator,
            diagnostics: *std.ArrayList(Diagnostic),
            context: CheckerContext,
            fn_node: ids.AstNodeId,
            run: Run,
        ) CheckerError!void {
            const typed_state: *State = @ptrCast(@alignCast(state));
            return scan_function(typed_state, src, allocator, diagnostics, context, fn_node, run);
        }

        fn finish(
            state: *anyopaque,
            src: *Source,
            allocator: std.mem.Allocator,
            diagnostics: *std.ArrayList(Diagnostic),
        ) CheckerError!void {
            const typed_state: *State = @ptrCast(@alignCast(state));
            const finish_fn = finish_file orelse @compileError("the finish adapter requires finish_file");
            return finish_fn(typed_state, src, allocator, diagnostics);
        }
    };
    return .{
        .profile = profile,
        .include_tests = include_tests,
        .createStateFn = Adapter.createState,
        .destroyStateFn = Adapter.destroyState,
        .scanFn = Adapter.scan,
        .finishFn = if (finish_file != null) Adapter.finish else null,
    };
}

/// Explores every function once per profile and lets each checker scan the result.
/// Every checker in `checkers` must have an `engine_scan`.
pub fn runScans(
    src: *Source,
    allocator: std.mem.Allocator,
    diagnostics: *std.ArrayList(Diagnostic),
    context: CheckerContext,
    checkers: []const *const Checker,
) CheckerError!void {
    inline for (comptime std.enums.values(Profile)) |profile| {
        try runProfile(profile, src, allocator, diagnostics, context, checkers);
    }
}

const Member = struct {
    scan: *const Scan,
    state: *anyopaque,
};

fn runProfile(
    comptime profile: Profile,
    src: *Source,
    allocator: std.mem.Allocator,
    diagnostics: *std.ArrayList(Diagnostic),
    context: CheckerContext,
    checkers: []const *const Checker,
) CheckerError!void {
    var members: std.ArrayList(Member) = .empty;
    defer {
        for (members.items) |member| member.scan.destroyStateFn(member.state, allocator);
        members.deinit(allocator);
    }

    var any_tests = false;
    for (checkers) |checker| {
        const scan = checker.engine_scan orelse unreachable;
        if (scan.profile != profile) continue;
        try members.ensureUnusedCapacity(allocator, 1);
        const state = try scan.createStateFn(allocator);
        members.appendAssumeCapacity(.{ .scan = scan, .state = state });
        any_tests = any_tests or scan.include_tests;
    }
    if (members.items.len == 0) return;

    const tree = src.ast() catch return;
    const tags = tree.nodes.items(.tag);
    for (0..tags.len) |i| {
        const wanted = switch (tags[i]) {
            .fn_decl => true,
            .test_decl => any_tests,
            else => false,
        };
        if (!wanted) continue;
        const is_test = tags[i] == .test_decl;
        try analyzeFunction(profile, src, allocator, diagnostics, context, ids.astId(@intCast(i)), is_test, members.items);
    }

    for (members.items) |member| {
        if (member.scan.finishFn) |finish| try finish(member.state, src, allocator, diagnostics);
    }
}

fn analyzeFunction(
    comptime profile: Profile,
    src: *Source,
    allocator: std.mem.Allocator,
    diagnostics: *std.ArrayList(Diagnostic),
    context: CheckerContext,
    fn_node: ids.AstNodeId,
    is_test: bool,
    members: []const Member,
) CheckerError!void {
    var interested = false;
    for (members) |member| {
        if (!is_test or member.scan.include_tests) interested = true;
    }
    if (!interested) return;

    var cfg_handle = (context.getOrBuildCfg(allocator, src, fn_node) catch return) orelse return;
    defer cfg_handle.deinit();

    var engine = AnalysisEngine.initWithSource(allocator, cfg_handle.cfg, src);
    defer engine.deinit();
    engine.setCheckerName("engine");
    if (profile == .typed) {
        if (context.type_context) |type_ctx| {
            engine.setTypeContext(type_ctx);
        }
    }
    if (context.cached_artifacts) |artifacts| {
        engine.setCachedArtifacts(artifacts);
    }
    if (context.build_metadata) |metadata| {
        engine.setBuildMetadata(metadata);
    }
    if (profile == .typed) {
        if (context.config) |config| {
            engine.setConfig(config);
        }
    }
    if (context.analysis_limits.max_worklist_steps) |steps| {
        engine.setMaxWorklistSteps(steps);
    }
    if (context.analysis_limits.max_states_per_point) |max| {
        engine.setMaxStatesPerPoint(max);
    }
    if (context.analysis_limits.use_widening) |use_w| {
        engine.setUseWidening(use_w);
    }

    var completed = true;
    engine.run() catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.AnalysisLimitExceeded => completed = false,
    };
    if (context.analysis_stats) |stats| {
        stats.recordRun();
        stats.recordWidening(engine.getGraph().getWidenedNodeCount(), engine.getGraph().getWideningConvergedCount());
    }

    if (context.dump_exploded_graph_dir) |dir| {
        engine_mod.dot.writeExplodedGraphToFile(engine.getGraph(), context.io_context, dir, src.getFilePath(), cfg_handle.cfg.fn_name, allocator);
    }
    if (context.dump_annotated_cfg_dir) |dir| {
        engine_mod.dot.writeAnnotatedCfgToFile(engine.getGraph(), context.io_context, dir, src.getFilePath(), cfg_handle.cfg.fn_name, allocator);
    }
    if (context.dump_path_trace_dir) |dir| {
        engine_mod.dot.writePathTracesToFile(engine.getGraph(), context.io_context, dir, src.getFilePath(), cfg_handle.cfg.fn_name, allocator);
    }

    const run: Run = .{ .engine = &engine, .cfg = cfg_handle.cfg, .completed = completed };
    for (members) |member| {
        if (is_test and !member.scan.include_tests) continue;
        try member.scan.scanFn(member.state, src, allocator, diagnostics, context, fn_node, run);
    }
}

const optional_unwrap_engine = @import("optional_unwrap_engine.zig");
const divide_by_zero_engine = @import("divide_by_zero_engine.zig");
const slice_bounds_engine = @import("slice_bounds_engine.zig");
const store_violations_engine = @import("store_violations_engine.zig");
const empty_catch_engine = @import("empty_catch_engine.zig");
const swallowed_error = @import("swallowed_error.zig");

const all_scan_checkers = [_]*const Checker{
    &optional_unwrap_engine.OptionalUnwrapEngineChecker.checker,
    &divide_by_zero_engine.DivideByZeroEngineChecker.checker,
    &slice_bounds_engine.SliceBoundsEngineChecker.checker,
    &store_violations_engine.StoreViolationsEngineChecker.checker,
    &empty_catch_engine.EmptyCatchEngineChecker.checker,
    &swallowed_error.SwallowedErrorChecker.checker,
};

const sample_source =
    \\fn unwrap(x: ?u32) u32 {
    \\    return x.?;
    \\}
    \\
    \\fn divide(a: u32) u32 {
    \\    const zero: u32 = 0;
    \\    return a / zero;
    \\}
    \\
    \\fn fallible() !void {}
    \\
    \\fn empty() void {
    \\    fallible() catch {};
    \\}
    \\
    \\test "unwrap in test" {
    \\    const x: ?u32 = null;
    \\    _ = x.?;
    \\}
;

fn ruleCounts(diagnostics: []const Diagnostic, counts: *std.StringHashMap(usize)) !void {
    for (diagnostics) |diagnostic| {
        const entry = try counts.getOrPutValue(diagnostic.rule_id, 0);
        entry.value_ptr.* += 1;
    }
}

fn freeDiagnostics(allocator: std.mem.Allocator, diagnostics: *std.ArrayList(Diagnostic)) void {
    for (diagnostics.items) |*diagnostic| diagnostic.deinit(allocator);
    diagnostics.deinit(allocator);
}

test "runScans explores each function once per profile" {
    const allocator = std.testing.allocator;
    var source = Source.init(allocator, "sample.zig", sample_source);
    defer source.deinit();

    var stats: checker_mod.AnalysisStats = .{};
    var diagnostics: std.ArrayList(Diagnostic) = .empty;
    defer freeDiagnostics(allocator, &diagnostics);

    try runScans(&source, allocator, &diagnostics, .{ .build_metadata = null, .analysis_stats = &stats }, &all_scan_checkers);

    // Typed profile: four functions and one test (the unwrap, divide and slice checkers scan tests).
    // Untyped profile: four functions. Running each checker on its own takes 5 + 5 + 5 + 4 + 4 + 4 runs.
    try std.testing.expectEqual(@as(u64, 9), stats.total_runs);
}

test "runScans reports the same diagnostics as running each checker on its own" {
    const allocator = std.testing.allocator;

    var together_source = Source.init(allocator, "sample.zig", sample_source);
    defer together_source.deinit();
    var together: std.ArrayList(Diagnostic) = .empty;
    defer freeDiagnostics(allocator, &together);
    try runScans(&together_source, allocator, &together, .{ .build_metadata = null }, &all_scan_checkers);

    var separate: std.ArrayList(Diagnostic) = .empty;
    defer freeDiagnostics(allocator, &separate);
    for (all_scan_checkers) |checker| {
        var source = Source.init(allocator, "sample.zig", sample_source);
        defer source.deinit();
        try checker.checkAst(&source, allocator, &separate, .{ .build_metadata = null });
    }

    var together_counts = std.StringHashMap(usize).init(allocator);
    defer together_counts.deinit();
    var separate_counts = std.StringHashMap(usize).init(allocator);
    defer separate_counts.deinit();
    try ruleCounts(together.items, &together_counts);
    try ruleCounts(separate.items, &separate_counts);

    try std.testing.expect(together.items.len > 0);
    try std.testing.expectEqual(separate.items.len, together.items.len);
    var iterator = separate_counts.iterator();
    while (iterator.next()) |entry| {
        try std.testing.expectEqual(entry.value_ptr.*, together_counts.get(entry.key_ptr.*) orelse 0);
    }
}

const OrderProbe = struct {
    var seen: [4]Profile = undefined;
    var count: usize = 0;

    fn scanner(comptime profile: Profile) Scan {
        const Hooks = struct {
            fn scanFunction(
                _: *NoState,
                _: *Source,
                _: std.mem.Allocator,
                _: *std.ArrayList(Diagnostic),
                _: CheckerContext,
                _: ids.AstNodeId,
                _: Run,
            ) CheckerError!void {
                seen[count] = profile;
                count += 1;
            }
        };
        return scanOf(NoState, profile, false, Hooks.scanFunction, null);
    }
};

test "runScans runs the typed profile last so its graph dumps are the ones left on disk" {
    const untyped_scan = OrderProbe.scanner(.untyped);
    const typed_scan = OrderProbe.scanner(.typed);
    const untyped_checker: Checker = .{ .name = "untyped-probe", .default_severity = .warning, .checkAstFn = null, .engine_scan = &untyped_scan };
    const typed_checker: Checker = .{ .name = "typed-probe", .default_severity = .warning, .checkAstFn = null, .engine_scan = &typed_scan };

    const allocator = std.testing.allocator;
    var source = Source.init(allocator, "sample.zig", "fn a() void {}\nfn b() void {}\n");
    defer source.deinit();
    var diagnostics: std.ArrayList(Diagnostic) = .empty;
    defer freeDiagnostics(allocator, &diagnostics);

    OrderProbe.count = 0;
    // The typed checker is registered first on purpose: the order must not depend on registration.
    try runScans(&source, allocator, &diagnostics, .{ .build_metadata = null }, &.{ &typed_checker, &untyped_checker });

    try std.testing.expectEqualSlices(Profile, &.{ .untyped, .untyped, .typed, .typed }, OrderProbe.seen[0..OrderProbe.count]);
}
