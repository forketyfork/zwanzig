const std = @import("std");
const scan = @import("optional_unwrap/scan.zig");
const checker_mod = @import("../checker.zig");
const Checker = checker_mod.Checker;
const CheckerError = checker_mod.CheckerError;
const Diagnostic = checker_mod.Diagnostic;
const Source = @import("../source.zig").Source;
const ids = @import("../ids.zig");
const engine_scan = @import("engine_scan.zig");
const LocalAnswers = @import("../semantic/comptime_known.zig").LocalAnswers;

/// Engine-based checker that detects forced optional unwraps (.?) that may panic at runtime.
/// Uses CFG analysis to track when optionals have been checked for null.
///
/// Safe patterns (no warning):
/// - `if (x != null) { x.? }` - null check guards the unwrap
/// - `if (x) |val| { ... }` - payload capture pattern
/// - `orelse` - provides fallback value
///
/// Warned patterns:
/// - `x.?` without prior null check on the same path
pub const OptionalUnwrapEngineChecker = struct {
    pub const checker: Checker = .{
        .name = "optional-unwrap",
        .default_severity = .warning,
        .checkAstFn = checkAst,
        .engine_scan = &engine_scan_hooks,
    };

    const engine_scan_hooks = engine_scan.scanOf(State, .typed, true, scanFunction, null);

    const State = struct {
        reported: std.AutoHashMap(u32, void),
        /// Made for the first function that has an unwrap to judge.
        locals: ?LocalAnswers = null,

        pub fn init(allocator: std.mem.Allocator) State {
            return .{ .reported = .init(allocator) };
        }

        pub fn deinit(self: *State) void {
            if (self.locals) |*locals| locals.deinit(self.reported.allocator);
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
        try scan.scanForUnsafeUnwraps(src, allocator, diagnostics, tree, run.engine, run.cfg, &state.reported, &state.locals, fn_node);
    }
};

// Tests
test "OptionalUnwrapEngineChecker initialization" {
    const testing = std.testing;
    try testing.expectEqualStrings("optional-unwrap", OptionalUnwrapEngineChecker.checker.name);
    try testing.expectEqual(checker_mod.Severity.warning, OptionalUnwrapEngineChecker.checker.default_severity);
}
