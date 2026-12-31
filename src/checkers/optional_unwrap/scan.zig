const std = @import("std");
const ast_walk = @import("../../ast_walk.zig");
const checker_mod = @import("../../checker.zig");
const Diagnostic = checker_mod.Diagnostic;
const CheckerError = checker_mod.CheckerError;
const Source = @import("../../source.zig").Source;
const ids = @import("../../ids.zig");
const guards = @import("guards.zig");
const diagnostics = @import("diagnostics.zig");
const engine_mod = @import("../../engine.zig");
const AnalysisEngine = engine_mod.AnalysisEngine;
const ProgramState = @import("../../engine/state.zig").ProgramState;
const cfg_mod = @import("../../cfg.zig");
const Cfg = cfg_mod.Cfg;
const comptime_known = @import("../../semantic/comptime_known.zig");
const ComptimeKnown = comptime_known.ComptimeKnown;

pub fn scanForUnsafeUnwraps(
    src: *Source,
    allocator: std.mem.Allocator,
    diagnostics_list: *std.ArrayList(Diagnostic),
    tree: *const std.zig.Ast,
    engine: *AnalysisEngine,
    cfg: *const Cfg,
    reported: *std.AutoHashMap(u32, void),
    locals: *?comptime_known.LocalAnswers,
    fn_node: ids.AstNodeId,
) CheckerError!void {
    const tags = tree.nodes.items(.tag);
    const datas = tree.nodes.items(.data);

    // Scan only the AST nodes that are part of this function's body
    // We do this by walking the function body's AST subtree
    const fn_index = ids.astIndex(fn_node);
    if (fn_index >= tags.len) return;

    const parent_map = try allocator.alloc(u32, tags.len);
    defer allocator.free(parent_map);
    @memset(parent_map, 0);
    ast_walk.fillParentMap(tree, fn_index, parent_map);

    // Collect all unwrap_optional nodes within this function's body
    var unwraps: std.ArrayList(u32) = .empty;
    defer unwraps.deinit(allocator);

    try collectUnwrapsInSubtree(tree, fn_index, allocator, &unwraps);

    if (unwraps.items.len == 0) return;

    // A function that is declared in a test, such as a callback, is a part of the test
    const in_test = tags[fn_index] == .test_decl or isDeclaredInTest(tree, fn_index);

    const file = try src.semantics();
    if (locals.* == null) locals.* = try .init(reported.allocator, file);
    const answers = if (locals.*) |*ready| ready else unreachable;
    const known: ComptimeKnown = .{
        .file = file,
        .fn_node = fn_index,
        .locals = answers,
        .in_doubt = .runtime,
    };
    if (known.runsAtComptime()) return;

    for (unwraps.items) |ast_node| {
        // Skip if already reported
        if (reported.contains(ast_node)) continue;

        // Skip unwraps inside test assertion calls (expectEqual, expectEqualStrings, etc.)
        // These are intentional - the test will panic if the value is null
        if (try diagnostics.isInsideTestAssertion(src, tree, ast_node, parent_map, in_test)) continue;

        // Skip unwraps inside comptime type expressions (@typeInfo, @TypeOf, etc.)
        // These are evaluated at compile time and will produce a compile error, not a runtime panic
        if (diagnostics.isInsideComptimeTypeExpr(tree, ast_node, parent_map)) continue;

        // Get the variable being unwrapped
        const unwrapped_node = @intFromEnum(datas[ast_node].node_and_token[0]);

        // The compiler evaluates such an unwrap, and rejects it when the value is null
        if (known.isUnderComptime(ast_node)) continue;
        // The locals of a test belong to no function, so nothing is known about them here
        if (!in_test and !known.mentionsRuntimeValue(unwrapped_node)) continue;

        // Check if the unwrap is guarded by short-circuit evaluation (and/or operators)
        // or by a ternary if expression. These are AST-level guards that the CFG
        // doesn't track because short-circuit evaluation is implicit.
        if (guards.isGuardedByShortCircuit(tree, ast_node, unwrapped_node, parent_map)) continue;

        // Check if this is a lazy initialization pattern where we initialize
        // the optional before unwrapping it
        if (guards.isGuardedByLazyInit(tree, ast_node, unwrapped_node, parent_map)) continue;

        // Check if this is an early exit pattern where a null check leads to
        // continue/break/return, making subsequent code only reachable when non-null
        if (guards.isGuardedByEarlyExit(tree, ast_node, unwrapped_node, parent_map)) continue;

        // Check if this is a switch that exits on null before the unwrap
        if (guards.isGuardedBySwitchNullCase(tree, ast_node, unwrapped_node, parent_map)) continue;

        // Check if this is an assignment followed by immediate unwrap pattern
        // e.g., `x = foo() orelse return error; x.?`
        if (guards.isGuardedByPriorAssignment(tree, ast_node, unwrapped_node, parent_map)) continue;

        // Check if this is a method call with catch/early exit that ensures the field
        // e.g., `self.ensureTexture() catch return; ... self.texture.?`
        if (guards.isGuardedByMethodCallWithCatch(tree, ast_node, unwrapped_node, parent_map, fn_node)) continue;

        // Check if this is a labeled block invariant pattern
        // e.g., `const flag = blk: { x orelse break :blk false; ... }; if (flag) { x.? }`
        if (guards.isGuardedByLabeledBlockInvariant(tree, ast_node, unwrapped_node, parent_map)) continue;

        // Find the CFG node containing this AST node
        const cfg_node_idx = findCfgNodeForAst(cfg, ast_node, tree, parent_map);
        const node_idx = cfg_node_idx orelse {
            if (in_test) continue;
            // AST node not in CFG (possibly unreachable code) - report conservatively
            try diagnostics.reportUnsafeUnwrap(src, allocator, diagnostics_list, ast_node);
            try reported.put(ast_node, {});
            continue;
        };

        // Check if the variable is proven non-null at this point
        const statement = statementHolding(cfg, node_idx, ast_node, tree);
        const cases: AnalysisEngine.Cases = if (statement) |stmt|
            try engine.operandCases(ast_node, stmt, parent_map, cfg)
        else
            &.{&.{}};
        const is_unsafe = if (in_test)
            // A panic makes the test fail, which is what an unwrap in a test is for
            isNullOnSomePath(engine, node_idx, unwrapped_node, cfg, statement != null)
        else
            !try isProvenNonNull(engine, node_idx, unwrapped_node, cfg, statement != null, cases);
        if (is_unsafe) {
            try diagnostics.reportUnsafeUnwrap(src, allocator, diagnostics_list, ast_node);
            try reported.put(ast_node, {});
        }
    }
}

fn isDeclaredInTest(tree: *const std.zig.Ast, fn_node: u32) bool {
    const fn_token = tree.nodes.items(.main_token)[fn_node];
    for (tree.nodes.items(.tag), 0..) |tag, i| {
        if (tag != .test_decl) continue;
        const node: std.zig.Ast.Node.Index = @enumFromInt(i);
        if (tree.firstToken(node) < fn_token and fn_token < tree.lastToken(node)) return true;
    }
    return false;
}

const UnwrapCollector = struct {
    allocator: std.mem.Allocator,
    out: *std.ArrayList(u32),
    stop: bool = false,

    pub fn visit(self: *UnwrapCollector, _: *const std.zig.Ast, node: u32, tag: std.zig.Ast.Node.Tag) std.mem.Allocator.Error!void {
        if (tag == .unwrap_optional) try self.out.append(self.allocator, node);
    }
};

fn collectUnwrapsInSubtree(
    tree: *const std.zig.Ast,
    root: u32,
    allocator: std.mem.Allocator,
    out: *std.ArrayList(u32),
) CheckerError!void {
    var collector: UnwrapCollector = .{ .allocator = allocator, .out = out };
    try ast_walk.walk(UnwrapCollector, tree, root, &collector);
}

fn findCfgNodeForAst(cfg: *const Cfg, ast_node: u32, tree: *const std.zig.Ast, parent_map: []const u32) ?ids.CfgNodeId {
    const main_tokens = tree.nodes.items(.main_token);
    const token_starts = tree.tokens.items(.start);

    if (ast_node >= main_tokens.len) return null;

    const target_pos = token_starts[main_tokens[ast_node]];

    if (findCfgNodeWithTrailingToken(cfg, ast_node, tree, parent_map)) |cfg_node| return cfg_node;

    var best_match: ?ids.CfgNodeId = null;
    var best_start: u32 = 0;

    for (cfg.nodes.items, 0..) |node, idx| {
        if (node.ir_node.ast_node) |node_ast| {
            if (node_ast >= main_tokens.len) continue;
            const cfg_pos = token_starts[main_tokens[node_ast]];

            // Find CFG nodes that start at or before the target position
            // and pick the one that starts closest to the target
            if (cfg_pos <= target_pos and cfg_pos >= best_start) {
                best_start = cfg_pos;
                best_match = ids.cfgId(@intCast(idx));
            }
        }
    }

    return best_match;
}

/// The main token of an assignment, a binary operator or a call sits after its left operand, so the
/// search by token position misses it for an unwrap in that operand, as in `x.? -= 1;`, and takes the
/// statement before. This finds the innermost such parent that has a CFG node.
fn findCfgNodeWithTrailingToken(
    cfg: *const Cfg,
    ast_node: u32,
    tree: *const std.zig.Ast,
    parent_map: []const u32,
) ?ids.CfgNodeId {
    const main_tokens = tree.nodes.items(.main_token);

    var node = parent_map[ast_node];
    while (node != 0) : (node = parent_map[node]) {
        if (main_tokens[node] <= main_tokens[ast_node]) continue;
        for (cfg.nodes.items, 0..) |cfg_node, idx| {
            if (cfg_node.ir_node.ast_node == node) return ids.cfgId(@intCast(idx));
        }
    }
    return null;
}

/// The statement of the CFG node, when the unwrap is a part of it.
fn statementHolding(cfg: *const Cfg, cfg_node_idx: ids.CfgNodeId, unwrap_node: u32, tree: *const std.zig.Ast) ?u32 {
    const cfg_node = cfg.getNode(cfg_node_idx) orelse return null;
    const stmt = cfg_node.ir_node.ast_node orelse return null;
    const unwrap_token = tree.nodes.items(.main_token)[unwrap_node];
    const is_inside = tree.firstToken(@enumFromInt(stmt)) <= unwrap_token and unwrap_token <= tree.lastToken(@enumFromInt(stmt));
    return if (is_inside) stmt else null;
}

/// `unwrap_in_node` says that the CFG node is the statement that holds the unwrap. The unwrap
/// then runs before the statement takes effect, as in `x = x.?.next`, so only the states before
/// the node count. Otherwise the node is the statement before the unwrap, and every state counts.
/// `cases` are the ways in which the statement gets to the unwrap.
fn isProvenNonNull(
    engine: *AnalysisEngine,
    cfg_node_idx: ids.CfgNodeId,
    unwrapped_node: u32,
    cfg: *const Cfg,
    unwrap_in_node: bool,
    cases: AnalysisEngine.Cases,
) CheckerError!bool {
    const var_id = engine.resolveVarIdFromExpr(unwrapped_node, cfg) orelse return false;

    var found_states = false;
    for (engine.getGraph().nodes.items) |exploded_node| {
        if (exploded_node.point.node_index != cfg_node_idx) continue;
        if (unwrap_in_node and exploded_node.point.kind != .pre) continue;
        found_states = true;

        for (cases) |facts| {
            if (facts.len == 0) {
                if (!holdsNonNull(&exploded_node.state, var_id)) return false;
                continue;
            }
            var state = try exploded_node.state.clone(engine.allocator);
            defer state.deinit();
            try state.addConstraints(facts);
            if (state.isSatisfiable() and !holdsNonNull(&state, var_id)) return false;
        }
    }

    // If we found no states at this point, be conservative
    return found_states;
}

/// Whether the engine reaches the unwrap in a state where the value is known to be null.
fn isNullOnSomePath(
    engine: *AnalysisEngine,
    cfg_node_idx: ids.CfgNodeId,
    unwrapped_node: u32,
    cfg: *const Cfg,
    unwrap_in_node: bool,
) bool {
    const var_id = engine.resolveVarIdFromExpr(unwrapped_node, cfg) orelse return false;
    for (engine.getGraph().nodes.items) |exploded_node| {
        if (exploded_node.point.node_index != cfg_node_idx) continue;
        if (exploded_node.point.kind != (if (unwrap_in_node) @TypeOf(exploded_node.point.kind).pre else .post)) continue;
        if (exploded_node.state.getVar(var_id)) |value| {
            if (value == .null_val) return true;
        }
        if (exploded_node.state.hasNullConstraint(var_id)) return true;
    }
    return false;
}

fn holdsNonNull(state: *const ProgramState, var_id: ids.VarId) bool {
    if (state.getVar(var_id)) |value| switch (value) {
        .non_null, .concrete_int, .int_range, .concrete_bool => return true,
        .unknown, .null_val => {},
    };
    return state.hasNonNullConstraint(var_id);
}
