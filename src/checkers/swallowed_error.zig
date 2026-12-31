const std = @import("std");
const checker_mod = @import("../checker.zig");
const Checker = checker_mod.Checker;
const CheckerError = checker_mod.CheckerError;
const Diagnostic = checker_mod.Diagnostic;
const Source = @import("../source.zig").Source;
const ids = @import("../ids.zig");
const cfg_mod = @import("../cfg.zig");
const Cfg = cfg_mod.Cfg;
const CfgNodeId = ids.CfgNodeId;
const AstNodeId = ids.AstNodeId;
const engine_mod = @import("../engine.zig");
const engine_scan = @import("engine_scan.zig");
const handlers = @import("../analysis/handlers.zig");
const AnalysisEngine = engine_mod.AnalysisEngine;

/// Engine-based checker that detects catch blocks that swallow errors.
/// A handler that was written on purpose, as `analysis/handlers.zig` tells, is not reported.
/// Otherwise an error is considered "swallowed" when:
/// - The catch block has a non-empty handler body
/// - The handler does NOT rethrow the error (return error or propagate)
/// - The handler does NOT log the error (call to std.debug/log functions)
/// - The handler simply ignores the error and continues execution
///
/// This checker uses the CFG and analysis engine to trace error handling paths
/// and identify catch handlers that swallow errors without proper handling.
pub const SwallowedErrorChecker = struct {
    pub const checker: Checker = .{
        .name = "swallowed-error",
        .default_severity = .warning,
        .checkAstFn = checkAst,
        .engine_scan = &engine_scan_hooks,
    };

    const engine_scan_hooks = engine_scan.scanOf(engine_scan.NoState, .untyped, false, scanFunction, null);

    fn checkAst(
        src: *Source,
        allocator: std.mem.Allocator,
        diagnostics: *std.ArrayList(Diagnostic),
        context: checker_mod.CheckerContext,
    ) CheckerError!void {
        try engine_scan.runScans(src, allocator, diagnostics, context, &.{&checker});
    }

    fn scanFunction(
        _: *engine_scan.NoState,
        src: *Source,
        allocator: std.mem.Allocator,
        diagnostics: *std.ArrayList(Diagnostic),
        context: checker_mod.CheckerContext,
        _: AstNodeId,
        run: engine_scan.Run,
    ) CheckerError!void {
        const cfg = run.cfg;
        const engine_ok = run.completed;
        const tree = src.ast() catch return;
        const data = tree.nodes.items(.data);
        const report_defaults = reportsDefaults(context);

        // Examine CFG nodes for catch_expr with swallowed errors
        for (cfg.nodes.items) |cfg_node| {
            if (cfg_node.ir_node.tag == .catch_expr) {
                const catch_ast = cfg_node.ir_node.ast_node orelse continue;
                const handler_node: u32 = @intFromEnum(data[catch_ast].node_and_node[1]);
                if (isProngLessSwitch(tree, handler_node)) continue;
                if (!report_defaults and handlers.isStatedDefault(tree, @enumFromInt(handler_node))) continue;
                const handler_ast = ids.astId(handler_node);
                const engine_ptr: ?*const AnalysisEngine = if (engine_ok) run.engine else null;
                if (try isErrorSwallowed(cfg, cfg_node.index, handler_ast, tree, engine_ptr, allocator)) {
                    // Asked last: it reads the whole tree.
                    const bindings = try src.bindings();
                    if (try handlers.isHandledOnPurpose(allocator, tree, bindings, @enumFromInt(catch_ast))) continue;
                    // Get source range from IR node
                    if (cfg_node.ir_node.source_range) |range| {
                        const diag = Diagnostic.init(
                            allocator,
                            src.getFilePath(),
                            "swallowed-error",
                            .warning,
                            "Error is swallowed without logging or rethrowing. Handle it, or explain in a comment inside the handler why it is ignored.",
                            range,
                        ) catch return;

                        diagnostics.append(allocator, diag) catch return;
                    }
                }
            }
        }
    }

    fn reportsDefaults(context: checker_mod.CheckerContext) bool {
        const config = context.config orelse return false;
        const settings = config.ruleSettings("swallowed-error") orelse return false;
        return settings.report_defaults;
    }

    /// `catch |err| switch (err) {}` is how code discards an empty error set: the compiler
    /// rejects it for any other set, and the handler never runs.
    fn isProngLessSwitch(tree: *const std.zig.Ast, node: u32) bool {
        switch (tree.nodes.items(.tag)[node]) {
            .@"switch", .switch_comma => return tree.switchFull(@enumFromInt(node)).ast.cases.len == 0,
            else => return false,
        }
    }

    /// Check if a catch_expr swallows an error.
    /// An error is swallowed if:
    /// 1. The catch handler is non-empty (has actual statements)
    /// 2. The handler does NOT return an error
    /// 3. The handler does NOT appear to log the error
    /// 4. The handler completes normally (reaches merge point) or goes on with a `break` or a
    ///    `continue`
    fn isErrorSwallowed(
        cfg: *const Cfg,
        catch_node_idx: CfgNodeId,
        handler_ast: AstNodeId,
        tree: *const std.zig.Ast,
        engine: ?*const AnalysisEngine,
        allocator: std.mem.Allocator,
    ) CheckerError!bool {
        // Find the catch_error edge
        var handler_entry: ?CfgNodeId = null;
        var merge_node: ?CfgNodeId = null;

        for (cfg.edges.items) |edge| {
            if (edge.from == catch_node_idx) {
                if (edge.kind == .catch_error) {
                    handler_entry = edge.to;
                } else if (edge.kind == .catch_success) {
                    // Track the merge node (where catch_success goes)
                    merge_node = edge.to;
                }
            }
        }

        // If no handler entry, no swallowed error (empty catch is handled separately)
        const entry = handler_entry orelse return false;

        // If handler entry is directly the merge node, it's empty (not swallowed)
        // This is the correct way to detect empty handlers - comparing to merge node
        if (merge_node != null and entry == merge_node.?) {
            return false;
        }

        // Trace through the handler to see if it:
        // 1. Returns an error (good)
        // 2. Contains a call (potentially logging)
        // 3. Just falls through (swallowed error)
        const scan = scanHandlerTokens(tree, handler_ast);
        var has_return = scan.has_return;
        var has_call = scan.has_call;
        var goes_on_with_jump = false;
        var current_nodes: std.ArrayList(CfgNodeId) = .empty;
        defer current_nodes.deinit(allocator);
        var visited = std.AutoHashMap(CfgNodeId, void).init(allocator);
        defer visited.deinit();

        try current_nodes.append(allocator, entry);

        while (current_nodes.items.len > 0) {
            const node_idx = current_nodes.pop() orelse continue;

            if (visited.contains(node_idx)) continue;
            try visited.put(node_idx, {});

            // Stop if we reach the merge node
            if (merge_node != null and node_idx == merge_node.?) {
                continue;
            }

            const cfg_node = cfg.getNode(node_idx) orelse continue;

            // The code behind the jump is not a part of the handler.
            if (jumpOf(tree, cfg_node.ir_node.ast_node)) |jump| {
                // `break :blk err` gives the error to the code around the block.
                if (readsCapture(tree, ids.astIndex(handler_ast), jump)) return false;
                goes_on_with_jump = true;
                continue;
            }

            switch (cfg_node.ir_node.tag) {
                .ret => {
                    has_return = true;
                },
                .call => {
                    has_call = true;
                },
                else => {},
            }

            // Find successors within the handler
            for (cfg.edges.items) |edge| {
                if (edge.from == node_idx) {
                    // Don't follow edges that leave the handler context
                    if (edge.kind != .catch_success) {
                        try current_nodes.append(allocator, edge.to);
                    }
                }
            }
        }

        // Check using the analysis engine for error state paths
        var reaches_merge_from_error = false;
        if (engine) |eng| {
            const graph = eng.getGraph();

            // Look for exploded nodes at the merge point with error_handled state
            if (merge_node) |merge| {
                for (graph.nodes.items) |exploded_node| {
                    if (exploded_node.point.node_index == merge and
                        exploded_node.point.kind == .pre)
                    {
                        // This node reached the merge - check if it came from error handler
                        // by looking at predecessors
                        for (exploded_node.predecessors.items) |pred_idx| {
                            if (graph.getNode(pred_idx)) |pred_node| {
                                if (pred_node.state.getErrorState() == .error_handled) {
                                    reaches_merge_from_error = true;
                                    break;
                                }
                            }
                        }
                    }
                }
            }
        }

        // Error is swallowed if:
        // - Handler reaches merge without return
        // - Handler doesn't have a call (potential logging)
        // - Analysis shows error path reaches normal completion
        if (engine != null and !has_return and !has_call and reaches_merge_from_error) {
            return true;
        }
        if (goes_on_with_jump and !has_return and !has_call) return true;

        // Also flag as swallowed if there's no return and no call even without engine check
        // This catches cases where the CFG structure shows a non-empty handler that
        // doesn't do anything useful
        if (!has_return and !has_call and handler_entry != merge_node) {
            // Verify the handler actually has statements by checking it's not just going to merge
            var nodes_in_handler: u32 = 0;
            var iter = visited.iterator();
            while (iter.next()) |_| {
                nodes_in_handler += 1;
            }
            // If we visited more than just the entry node, there's a handler body
            if (nodes_in_handler > 1) {
                return true;
            }
        }

        return false;
    }

    fn jumpOf(tree: *const std.zig.Ast, ast_node: ?u32) ?u32 {
        const node = ast_node orelse return null;
        return switch (tree.nodeTag(@enumFromInt(node))) {
            .@"break", .@"continue" => node,
            else => null,
        };
    }

    /// True when the code of `node` names the error that `catch |err|` captures for the handler.
    fn readsCapture(tree: *const std.zig.Ast, handler: u32, node: u32) bool {
        const handler_start = tree.firstToken(@enumFromInt(handler));
        if (handler_start < 2 or tree.tokenTag(handler_start - 1) != .pipe) return false;
        const capture = tree.tokenSlice(handler_start - 2);
        var token = tree.firstToken(@enumFromInt(node));
        while (token <= tree.lastToken(@enumFromInt(node))) : (token += 1) {
            if (tree.tokenTag(token) == .identifier and std.mem.eql(u8, tree.tokenSlice(token), capture)) return true;
        }
        return false;
    }

    const TokenScan = struct {
        has_return: bool,
        has_call: bool,
    };

    fn scanHandlerTokens(tree: *const std.zig.Ast, handler_ast: AstNodeId) TokenScan {
        if (ids.astIndex(handler_ast) == 0) {
            return .{ .has_return = false, .has_call = false };
        }
        const token_tags = tree.tokens.items(.tag);
        const ast_index = ids.astIndex(handler_ast);
        const first = tree.firstToken(@enumFromInt(ast_index));
        const last = tree.lastToken(@enumFromInt(ast_index));
        if (first >= token_tags.len) {
            return .{ .has_return = false, .has_call = false };
        }
        var has_return = false;
        var has_call = false;
        var i = first;
        const end = if (last < token_tags.len) last else token_tags.len - 1;
        while (i <= end) : (i += 1) {
            const tag = token_tags[i];
            if (tag == .keyword_return) {
                has_return = true;
            }
            if (!has_call and (tag == .identifier or tag == .builtin)) {
                var j = i + 1;
                if (j <= end and token_tags[j] == .period) {
                    while (j + 1 <= end and token_tags[j] == .period and token_tags[j + 1] == .identifier) {
                        j += 2;
                    }
                }
                if (j <= end and token_tags[j] == .l_paren) {
                    has_call = true;
                }
            }
        }
        return .{ .has_return = has_return, .has_call = has_call };
    }
};

test "swallowed_error - no diagnostic for catch with a prong-less switch" {
    const testing = std.testing;
    const allocator = testing.allocator;

    const code: [:0]const u8 =
        \\const E = error{};
        \\fn foo() E!i32 {
        \\    return 1;
        \\}
        \\fn bar() i32 {
        \\    return foo() catch |err| switch (err) {};
        \\}
    ;
    var source = Source.init(allocator, "test.zig", code);
    defer source.deinit();

    var diagnostics: std.ArrayList(Diagnostic) = .empty;
    defer diagnostics.deinit(allocator);
    defer for (diagnostics.items) |diag| allocator.free(@constCast(diag.message));

    const context = checker_mod.CheckerContext{ .build_metadata = null };
    try SwallowedErrorChecker.checker.checkAst(&source, allocator, &diagnostics, context);

    try testing.expectEqual(@as(usize, 0), diagnostics.items.len);
}

test "swallowed_error - diagnostic for catch with a switch whose prongs drop the error" {
    const testing = std.testing;
    const allocator = testing.allocator;

    const code: [:0]const u8 =
        \\fn foo() anyerror!i32 {
        \\    return 1;
        \\}
        \\fn bar() i32 {
        \\    var y: i32 = 0;
        \\    _ = foo() catch |err| switch (err) {
        \\        error.A => {
        \\            y = 1;
        \\        },
        \\        else => {
        \\            y = 2;
        \\        },
        \\    };
        \\    return y;
        \\}
    ;
    var source = Source.init(allocator, "test.zig", code);
    defer source.deinit();

    var diagnostics: std.ArrayList(Diagnostic) = .empty;
    defer diagnostics.deinit(allocator);
    defer for (diagnostics.items) |diag| allocator.free(@constCast(diag.message));

    const context = checker_mod.CheckerContext{ .build_metadata = null };
    try SwallowedErrorChecker.checker.checkAst(&source, allocator, &diagnostics, context);

    try testing.expectEqual(@as(usize, 1), diagnostics.items.len);
}

test "swallowed_error - no diagnostic for catch that returns error" {
    const testing = std.testing;
    const allocator = testing.allocator;

    // Test case: catch that returns error (not swallowed)
    const code: [:0]const u8 =
        \\fn foo() !i32 {
        \\    return error.Failed;
        \\}
        \\fn bar() !i32 {
        \\    const x = foo() catch |err| {
        \\        return err;
        \\    };
        \\    return x;
        \\}
    ;
    var source = Source.init(allocator, "test.zig", code);
    defer source.deinit();

    var diagnostics: std.ArrayList(Diagnostic) = .empty;
    defer diagnostics.deinit(allocator);
    defer for (diagnostics.items) |diag| allocator.free(@constCast(diag.message));

    const context = checker_mod.CheckerContext{ .build_metadata = null };
    try SwallowedErrorChecker.checker.checkAst(&source, allocator, &diagnostics, context);

    try testing.expectEqual(@as(usize, 0), diagnostics.items.len);
}

test "swallowed_error - no diagnostic for catch handler that returns in switch" {
    const testing = std.testing;
    const allocator = testing.allocator;

    const code: [:0]const u8 =
        \\fn foo() !i32 {
        \\    return error.FontUnavailable;
        \\}
        \\fn bar() !i32 {
        \\    const x = foo() catch |err| switch (err) {
        \\        error.FontUnavailable => return err,
        \\        error.OutOfMemory => return err,
        \\    };
        \\    return x;
        \\}
    ;
    var source = Source.init(allocator, "test.zig", code);
    defer source.deinit();

    var diagnostics: std.ArrayList(Diagnostic) = .empty;
    defer diagnostics.deinit(allocator);
    defer for (diagnostics.items) |diag| allocator.free(@constCast(diag.message));

    const context = checker_mod.CheckerContext{ .build_metadata = null };
    try SwallowedErrorChecker.checker.checkAst(&source, allocator, &diagnostics, context);

    try testing.expectEqual(@as(usize, 0), diagnostics.items.len);
}

test "swallowed_error - no diagnostic for catch handler with call in switch" {
    const testing = std.testing;
    const allocator = testing.allocator;

    const code: [:0]const u8 =
        \\const std = @import("std");
        \\fn foo() !i32 {
        \\    return error.Failed;
        \\}
        \\fn bar() i32 {
        \\    const x = foo() catch |err| switch (err) {
        \\        error.Failed => std.debug.print("oops\\n", .{}),
        \\        else => {},
        \\    };
        \\    _ = x;
        \\    return 0;
        \\}
    ;
    var source = Source.init(allocator, "test.zig", code);
    defer source.deinit();

    var diagnostics: std.ArrayList(Diagnostic) = .empty;
    defer diagnostics.deinit(allocator);
    defer for (diagnostics.items) |diag| allocator.free(@constCast(diag.message));

    const context = checker_mod.CheckerContext{ .build_metadata = null };
    try SwallowedErrorChecker.checker.checkAst(&source, allocator, &diagnostics, context);

    try testing.expectEqual(@as(usize, 0), diagnostics.items.len);
}

test "swallowed_error - no diagnostic for catch with call (logging)" {
    const testing = std.testing;
    const allocator = testing.allocator;

    // Test case: catch that logs (has a call - not swallowed)
    const code: [:0]const u8 =
        \\const std = @import("std");
        \\fn foo() !i32 {
        \\    return error.Failed;
        \\}
        \\fn bar() i32 {
        \\    const x = foo() catch |err| {
        \\        std.debug.print("Error: {}\n", .{err});
        \\        return 0;
        \\    };
        \\    return x;
        \\}
    ;
    var source = Source.init(allocator, "test.zig", code);
    defer source.deinit();

    var diagnostics: std.ArrayList(Diagnostic) = .empty;
    defer diagnostics.deinit(allocator);
    defer for (diagnostics.items) |diag| allocator.free(@constCast(diag.message));

    const context = checker_mod.CheckerContext{ .build_metadata = null };
    try SwallowedErrorChecker.checker.checkAst(&source, allocator, &diagnostics, context);

    try testing.expectEqual(@as(usize, 0), diagnostics.items.len);
}

test "swallowed_error - no diagnostic for empty catch" {
    const testing = std.testing;
    const allocator = testing.allocator;

    // Test case: empty catch (handled by empty-catch rule, not swallowed-error)
    const code: [:0]const u8 =
        \\fn foo() !i32 {
        \\    return 42;
        \\}
        \\fn bar() void {
        \\    const x = foo() catch {};
        \\    _ = x;
        \\}
    ;
    var source = Source.init(allocator, "test.zig", code);
    defer source.deinit();

    var diagnostics: std.ArrayList(Diagnostic) = .empty;
    defer diagnostics.deinit(allocator);
    defer for (diagnostics.items) |diag| allocator.free(@constCast(diag.message));

    const context = checker_mod.CheckerContext{ .build_metadata = null };
    try SwallowedErrorChecker.checker.checkAst(&source, allocator, &diagnostics, context);

    try testing.expectEqual(@as(usize, 0), diagnostics.items.len);
}

test "swallowed_error - detects swallowed error with assignment only" {
    const testing = std.testing;
    const allocator = testing.allocator;

    // Test case: catch that just assigns to a variable (swallowed)
    const code: [:0]const u8 =
        \\fn foo() !i32 {
        \\    return error.Failed;
        \\}
        \\fn bar() i32 {
        \\    var y: i32 = 0;
        \\    const x = foo() catch |_| {
        \\        y = 1;
        \\    };
        \\    _ = x;
        \\    return y;
        \\}
    ;
    var source = Source.init(allocator, "test.zig", code);
    defer source.deinit();

    var diagnostics: std.ArrayList(Diagnostic) = .empty;
    defer diagnostics.deinit(allocator);
    defer for (diagnostics.items) |diag| allocator.free(@constCast(diag.message));

    const context = checker_mod.CheckerContext{ .build_metadata = null };
    try SwallowedErrorChecker.checker.checkAst(&source, allocator, &diagnostics, context);

    try testing.expectEqual(@as(usize, 1), diagnostics.items.len);
    try testing.expectEqualStrings("swallowed-error", diagnostics.items[0].rule_id);
    // The finding marks the `catch` keyword.
    const range = diagnostics.items[0].range;
    try testing.expectEqual(range.start.column + "catch".len, range.end.column);
}

test "swallowed_error - diagnostic for a handler that goes on with a jump" {
    const testing = std.testing;
    const allocator = testing.allocator;

    const code: [:0]const u8 =
        \\fn foo() anyerror!i32 {
        \\    return 1;
        \\}
        \\fn log(_: anyerror) void {}
        \\fn bar() i32 {
        \\    var sum: i32 = 0;
        \\    for (0..10) |_| {
        \\        sum += foo() catch continue;
        \\        sum += foo() catch break;
        \\        sum += foo() catch blk: {
        \\            break :blk 0;
        \\        };
        \\        sum += foo() catch |err| {
        \\            log(err);
        \\            continue;
        \\        };
        \\    }
        \\    return sum;
        \\}
    ;
    var source = Source.init(allocator, "test.zig", code);
    defer source.deinit();

    var diagnostics: std.ArrayList(Diagnostic) = .empty;
    defer diagnostics.deinit(allocator);
    defer for (diagnostics.items) |diag| allocator.free(@constCast(diag.message));

    const context = checker_mod.CheckerContext{ .build_metadata = null };
    try SwallowedErrorChecker.checker.checkAst(&source, allocator, &diagnostics, context);

    try testing.expectEqual(@as(usize, 3), diagnostics.items.len);
    for (diagnostics.items, [_]u32{ 8, 9, 10 }) |diag, line| try testing.expectEqual(line, diag.range.start.line);
}

test "swallowed_error - no diagnostic for a jump that passes the error on, nor for a later unreachable" {
    const testing = std.testing;
    const allocator = testing.allocator;

    const code: [:0]const u8 =
        \\fn foo() anyerror!i32 {
        \\    return 1;
        \\}
        \\fn log(_: anyerror) void {}
        \\fn bar() anyerror!i32 {
        \\    const result = blk: {
        \\        const x = foo() catch |err| break :blk err;
        \\        break :blk x;
        \\    };
        \\    const other = blk: {
        \\        break :blk foo() catch |err| {
        \\            log(err);
        \\            break :blk 0;
        \\        };
        \\    };
        \\    return (result catch 0) + other + (foo() catch unreachable);
        \\}
    ;
    var source = Source.init(allocator, "test.zig", code);
    defer source.deinit();

    var diagnostics: std.ArrayList(Diagnostic) = .empty;
    defer diagnostics.deinit(allocator);
    defer for (diagnostics.items) |diag| allocator.free(@constCast(diag.message));

    const context = checker_mod.CheckerContext{ .build_metadata = null };
    try SwallowedErrorChecker.checker.checkAst(&source, allocator, &diagnostics, context);

    // `result catch 0` drops the error.
    try testing.expectEqual(@as(usize, 1), diagnostics.items.len);
    try testing.expectEqual(@as(u32, 16), diagnostics.items[0].range.start.line);
}
