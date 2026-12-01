const std = @import("std");
const checker_mod = @import("../checker.zig");
const Checker = checker_mod.Checker;
const CheckerError = checker_mod.CheckerError;
const Diagnostic = checker_mod.Diagnostic;
const Source = @import("../source.zig").Source;
const ids = @import("../ids.zig");
const engine_scan = @import("engine_scan.zig");
const scan = @import("slice_bounds/scan.zig");

pub const SliceBoundsEngineChecker = struct {
    pub const checker: Checker = .{
        .name = "slice-bounds-engine",
        .default_severity = .err,
        .checkAstFn = checkAst,
        .engine_scan = &engine_scan_hooks,
    };

    const engine_scan_hooks = engine_scan.scanOf(State, .typed, true, scanFunction, null);

    const State = struct {
        reported: std.AutoHashMap(u32, void),

        pub fn init(allocator: std.mem.Allocator) State {
            return .{ .reported = .init(allocator) };
        }

        pub fn deinit(self: *State) void {
            self.reported.deinit();
        }
    };

    fn checkAst(
        src: *Source,
        allocator: std.mem.Allocator,
        diagnostics: *std.ArrayList(Diagnostic),
        context: checker_mod.CheckerContext,
    ) CheckerError!void {
        try engine_scan.runScans(src, allocator, diagnostics, context, &.{&checker});
    }

    fn scanFunction(
        state: *State,
        src: *Source,
        allocator: std.mem.Allocator,
        diagnostics: *std.ArrayList(Diagnostic),
        _: checker_mod.CheckerContext,
        fn_node: ids.AstNodeId,
        run: engine_scan.Run,
    ) CheckerError!void {
        if (!run.completed) return;
        const tree = src.ast() catch return;
        try scan.scanForBoundsViolations(src, allocator, diagnostics, tree, run.engine, run.cfg, fn_node, &state.reported);
    }
};

test "SliceBoundsEngineChecker initialization" {
    const testing = std.testing;
    try testing.expectEqualStrings("slice-bounds-engine", SliceBoundsEngineChecker.checker.name);
    try testing.expectEqual(checker_mod.Severity.err, SliceBoundsEngineChecker.checker.default_severity);
}
