const std = @import("std");
const checker_mod = @import("../checker.zig");
const Checker = checker_mod.Checker;
const CheckerError = checker_mod.CheckerError;
const Diagnostic = checker_mod.Diagnostic;
const Source = @import("../source.zig").Source;
const ids = @import("../ids.zig");
const engine_scan = @import("engine_scan.zig");
const scan = @import("divide_by_zero/scan.zig");

pub const DivideByZeroEngineChecker = struct {
    pub const checker: Checker = .{
        .name = "divide-by-zero-engine",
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
        try scan.scanForZeroDivisors(src, allocator, diagnostics, tree, run.engine, run.cfg, fn_node, &state.reported);
    }
};

test "DivideByZeroEngineChecker initialization" {
    const testing = std.testing;
    try testing.expectEqualStrings("divide-by-zero-engine", DivideByZeroEngineChecker.checker.name);
    try testing.expectEqual(checker_mod.Severity.err, DivideByZeroEngineChecker.checker.default_severity);
}
