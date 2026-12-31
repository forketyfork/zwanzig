const std = @import("std");
const log = std.log.scoped(.empty_catch_engine);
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
const engine_scan = @import("engine_scan.zig");
const handlers = @import("../analysis/handlers.zig");

/// Engine-based checker that detects empty catch blocks using CFG and ProgramState.
/// This checker uses control-flow analysis to identify catch expressions where the
/// error handler body is empty (no statements).
///
/// Unlike the AST-based empty_catch rule, this checker:
/// - Uses CFG structure to identify catch nodes and their handlers
/// - Leverages the analysis engine's error state tracking
/// - Can be extended to support more sophisticated error-handling patterns
pub const EmptyCatchEngineChecker = struct {
    pub const checker: Checker = .{
        .name = "empty-catch-engine",
        .default_severity = .warning,
        .checkAstFn = checkAst,
        .engine_scan = &engine_scan_hooks,
    };

    const empty_message = "Empty catch block. Handle the error, or explain in a comment inside the block why it is ignored.";

    const engine_scan_hooks = engine_scan.scanOf(engine_scan.NoState, .untyped, false, scanFunction, finishFile);

    fn checkAst(
        src: *Source,
        allocator: std.mem.Allocator,
        diagnostics: *std.ArrayList(Diagnostic),
        context: checker_mod.CheckerContext,
    ) CheckerError!void {
        try engine_scan.runScans(src, allocator, diagnostics, context, &.{&checker});
    }

    /// Catches at file scope (outside any function) have no CFG, so they are checked on the AST.
    fn finishFile(
        _: *engine_scan.NoState,
        src: *Source,
        allocator: std.mem.Allocator,
        diagnostics: *std.ArrayList(Diagnostic),
    ) CheckerError!void {
        try checkTopLevelCatches(src, allocator, diagnostics);
    }

    fn checkTopLevelCatches(
        src: *Source,
        allocator: std.mem.Allocator,
        diagnostics: *std.ArrayList(Diagnostic),
    ) CheckerError!void {
        const tree = src.ast() catch return;
        const tags = tree.nodes.items(.tag);
        const datas = tree.nodes.items(.data);
        const main_tokens = tree.nodes.items(.main_token);
        const token_tags = tree.tokens.items(.tag);

        // Build a list of function body token ranges (start, end)
        const Range = struct { start: u32, end: u32 };
        var fn_body_ranges: std.ArrayList(Range) = .empty;
        defer fn_body_ranges.deinit(allocator);

        for (tags, 0..) |tag, i| {
            if (tag == .fn_decl) {
                const fn_data = datas[i];
                const body_node: u32 = @intFromEnum(fn_data.node_and_node[1]);
                if (body_node != 0) {
                    // Get token range of the function body
                    const body_start = main_tokens[body_node];
                    const body_end = tree.lastToken(@enumFromInt(body_node));
                    fn_body_ranges.append(allocator, .{ .start = body_start, .end = body_end }) catch return;
                }
            }
        }

        // Find catch nodes that are not inside any function body (by token position)
        for (tags, 0..) |tag, node_idx| {
            if (tag == .@"catch") {
                const catch_token = main_tokens[node_idx];

                // Check if this catch token is inside any function body
                var inside_fn = false;
                for (fn_body_ranges.items) |range| {
                    if (catch_token >= range.start and catch_token <= range.end) {
                        inside_fn = true;
                        break;
                    }
                }

                if (!inside_fn) {
                    // Check if the catch has an empty body
                    const handler = datas[node_idx].node_and_node[1];
                    if (hasEmptyCatchBody(token_tags, catch_token) and !handlers.hasComment(tree, catch_token, handler)) {
                        const range = src.tokenRange(catch_token) catch |err| {
                            log.warn("failed to get source range: {}", .{err});
                            continue;
                        };

                        const diag = Diagnostic.init(
                            allocator,
                            src.getFilePath(),
                            "empty-catch-engine",
                            .warning,
                            empty_message,
                            range,
                        ) catch return;

                        diagnostics.append(allocator, diag) catch return;
                    }
                }
            }
        }
    }

    fn hasEmptyCatchBody(token_tags: []const std.zig.Token.Tag, catch_token: u32) bool {
        // Scan forward from catch token to find the block
        var token_idx = catch_token + 1;
        const num_tokens = token_tags.len;

        // Skip whitespace, comments, and potential |err| capture
        while (token_idx < num_tokens) {
            const tok_tag = token_tags[token_idx];

            if (tok_tag == .l_brace) {
                // Found the opening brace of the catch block
                // Check if the next token is the closing brace
                const next_token_idx = token_idx + 1;
                if (next_token_idx < num_tokens and token_tags[next_token_idx] == .r_brace) {
                    return true;
                }
                return false;
            } else if (tok_tag == .pipe) {
                // Skip past the |err| capture: | identifier |
                token_idx += 1;
                while (token_idx < num_tokens and token_tags[token_idx] != .pipe) {
                    token_idx += 1;
                }
            } else if (tok_tag == .semicolon or tok_tag == .r_paren or tok_tag == .r_brace) {
                // Hit a boundary without finding a block - not an empty block pattern
                return false;
            }
            token_idx += 1;
        }
        return false;
    }

    fn scanFunction(
        _: *engine_scan.NoState,
        src: *Source,
        allocator: std.mem.Allocator,
        diagnostics: *std.ArrayList(Diagnostic),
        _: checker_mod.CheckerContext,
        _: AstNodeId,
        run: engine_scan.Run,
    ) CheckerError!void {
        const cfg = run.cfg;
        const tree = try src.ast();

        // Examine CFG nodes for catch_expr with empty handlers
        for (cfg.nodes.items) |cfg_node| {
            // A `defer` cannot pass an error on, so `defer dir.close() catch {};` is what is left.
            if (cfg_node.ir_node.tag == .catch_expr and !cfg_node.is_deferred) {
                if (hasEmptyHandler(cfg, cfg_node.index)) {
                    const catch_node: std.zig.Ast.Node.Index = @enumFromInt(cfg_node.ir_node.ast_node orelse continue);
                    const handler = tree.nodeData(catch_node).node_and_node[1];
                    if (handlers.hasComment(tree, tree.nodeMainToken(catch_node), handler)) continue;
                    // Get source range from IR node
                    if (cfg_node.ir_node.source_range) |range| {
                        const diag = Diagnostic.init(
                            allocator,
                            src.getFilePath(),
                            "empty-catch-engine",
                            .warning,
                            empty_message,
                            range,
                        ) catch return;

                        diagnostics.append(allocator, diag) catch return;
                    }
                }
            }
        }
    }

    /// Check if a catch_expr node has an empty handler.
    /// A catch handler is considered empty if the catch_error edge goes directly
    /// to the same merge node as catch_success (no intervening handler nodes).
    fn hasEmptyHandler(cfg: *const Cfg, catch_node_idx: CfgNodeId) bool {
        // Find both catch_error and catch_success targets
        var catch_error_target: ?CfgNodeId = null;
        var catch_success_target: ?CfgNodeId = null;

        for (cfg.edges.items) |edge| {
            if (edge.from == catch_node_idx) {
                if (edge.kind == .catch_error) {
                    catch_error_target = edge.to;
                } else if (edge.kind == .catch_success) {
                    catch_success_target = edge.to;
                }
            }
        }

        // Empty handler: catch_error goes directly to the same merge node as catch_success
        if (catch_error_target != null and catch_success_target != null) {
            return catch_error_target.? == catch_success_target.?;
        }
        return false;
    }
};

test "empty_catch_engine - detects empty catch via CFG" {
    const testing = std.testing;
    const allocator = testing.allocator;

    // Test case: empty catch block
    const code1: [:0]const u8 =
        \\fn foo() !i32 {
        \\    return 42;
        \\}
        \\fn bar() void {
        \\    const x = foo() catch {};
        \\    _ = x;
        \\}
    ;
    var source1 = Source.init(allocator, "test.zig", code1);
    defer source1.deinit();

    var diagnostics: std.ArrayList(Diagnostic) = .empty;
    defer diagnostics.deinit(allocator);
    defer for (diagnostics.items) |diag| allocator.free(@constCast(diag.message));

    const context = checker_mod.CheckerContext{ .build_metadata = null };
    try EmptyCatchEngineChecker.checker.checkAst(&source1, allocator, &diagnostics, context);

    try testing.expectEqual(@as(usize, 1), diagnostics.items.len);
    try testing.expectEqualStrings("empty-catch-engine", diagnostics.items[0].rule_id);
    // The finding marks the `catch` keyword.
    const range = diagnostics.items[0].range;
    try testing.expectEqual(range.start.column + "catch".len, range.end.column);
}

test "empty_catch_engine - no diagnostic for non-empty catch" {
    const testing = std.testing;
    const allocator = testing.allocator;

    // Test case: non-empty catch block
    const code: [:0]const u8 =
        \\fn foo() !i32 {
        \\    return 42;
        \\}
        \\fn bar() i32 {
        \\    const x = foo() catch {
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
    try EmptyCatchEngineChecker.checker.checkAst(&source, allocator, &diagnostics, context);

    try testing.expectEqual(@as(usize, 0), diagnostics.items.len);
}

test "empty_catch_engine - detects catch with capture but empty body" {
    const testing = std.testing;
    const allocator = testing.allocator;

    // Test case: catch with error capture but empty body
    const code: [:0]const u8 =
        \\fn foo() !i32 {
        \\    return 42;
        \\}
        \\fn bar() void {
        \\    const x = foo() catch |_| {};
        \\    _ = x;
        \\}
    ;
    var source = Source.init(allocator, "test.zig", code);
    defer source.deinit();

    var diagnostics: std.ArrayList(Diagnostic) = .empty;
    defer diagnostics.deinit(allocator);
    defer for (diagnostics.items) |diag| allocator.free(@constCast(diag.message));

    const context = checker_mod.CheckerContext{ .build_metadata = null };
    try EmptyCatchEngineChecker.checker.checkAst(&source, allocator, &diagnostics, context);

    try testing.expectEqual(@as(usize, 1), diagnostics.items.len);
}

test "empty_catch_engine - detects empty catch at file scope" {
    const testing = std.testing;
    const allocator = testing.allocator;

    // Test case: empty catch block at top-level (file scope)
    const code: [:0]const u8 =
        \\fn tryFunc() !i32 {
        \\    return 42;
        \\}
        \\const x = tryFunc() catch {};
    ;
    var source = Source.init(allocator, "test.zig", code);
    defer source.deinit();

    var diagnostics: std.ArrayList(Diagnostic) = .empty;
    defer diagnostics.deinit(allocator);
    defer for (diagnostics.items) |diag| allocator.free(@constCast(diag.message));

    const context = checker_mod.CheckerContext{ .build_metadata = null };
    try EmptyCatchEngineChecker.checker.checkAst(&source, allocator, &diagnostics, context);

    try testing.expectEqual(@as(usize, 1), diagnostics.items.len);
    try testing.expectEqualStrings("empty-catch-engine", diagnostics.items[0].rule_id);
}

test "empty_catch_engine - no diagnostic for non-empty catch at file scope" {
    const testing = std.testing;
    const allocator = testing.allocator;

    // Test case: non-empty catch block at top-level
    const code: [:0]const u8 =
        \\fn tryFunc() !i32 {
        \\    return error.Failed;
        \\}
        \\const x = tryFunc() catch {
        \\    @compileError("initialization failed");
        \\};
    ;
    var source = Source.init(allocator, "test.zig", code);
    defer source.deinit();

    var diagnostics: std.ArrayList(Diagnostic) = .empty;
    defer diagnostics.deinit(allocator);
    defer for (diagnostics.items) |diag| allocator.free(@constCast(diag.message));

    const context = checker_mod.CheckerContext{ .build_metadata = null };
    try EmptyCatchEngineChecker.checker.checkAst(&source, allocator, &diagnostics, context);

    try testing.expectEqual(@as(usize, 0), diagnostics.items.len);
}
