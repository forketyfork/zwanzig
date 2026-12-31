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
const ShownComptime = @import("../../semantic/shown_comptime.zig").ShownComptime;

pub fn scanForUnsafeUnwraps(
    src: *Source,
    allocator: std.mem.Allocator,
    diagnostics_list: *std.ArrayList(Diagnostic),
    tree: *const std.zig.Ast,
    engine: *AnalysisEngine,
    cfg: *const Cfg,
    reported: *std.AutoHashMap(u32, void),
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
    const shown: ShownComptime = .{ .file = file, .fn_node = fn_index, .parent_map = parent_map };
    if (shown.isTypeFunction()) return;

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

        // The compiler runs the unwrap, or the value is the same in each run, so that the first
        // call shows a null
        if (shown.isUnderComptime(ast_node) or shown.isFixed(unwrapped_node)) continue;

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

        const node_idx = cfg.nodeOf(tree, parent_map, ast_node) orelse continue;

        const path = try engine.operandPath(ast_node, node_idx, parent_map, cfg);
        const is_unsafe = if (in_test)
            // A panic makes the test fail, which is what an unwrap in a test is for
            try isNullOnSomePath(engine, node_idx, unwrapped_node, cfg, path)
        else
            !try isProvenNonNull(engine, node_idx, unwrapped_node, cfg, path);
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

/// The unwrap runs before the statement of the node takes effect, as in `x = x.?.next`, so only the
/// states before the node count. An unwrap that no state gets to does not run. A path that exists
/// only when code changed a checked optional unseen counts when there is no other.
fn isProvenNonNull(
    engine: *AnalysisEngine,
    cfg_node_idx: ids.CfgNodeId,
    unwrapped_node: u32,
    cfg: *const Cfg,
    path: AnalysisEngine.OperandPath,
) std.mem.Allocator.Error!bool {
    const var_id = engine.resolveVarIdFromExpr(unwrapped_node, cfg) orelse return false;
    var found_other_path = false;
    var holds_in_doubt = true;
    for (engine.getGraph().nodes.items) |*exploded_node| {
        if (exploded_node.point.cfg != cfg or !cfg.hasSameCode(exploded_node.point.node_index, cfg_node_idx)) continue;
        if (exploded_node.point.kind != .pre) continue;
        const is_in_doubt = exploded_node.state.needs_unseen_change;
        if (!is_in_doubt) found_other_path = true;

        var states = try engine.statesAtOperand(&exploded_node.state, path, cfg);
        defer states.deinit();
        for (states.list.items) |*state| {
            if (holdsNonNull(state, var_id)) continue;
            if (is_in_doubt) {
                holds_in_doubt = false;
            } else if (!state.needs_unseen_change) {
                return false;
            }
        }
    }
    return found_other_path or holds_in_doubt;
}

/// Whether the engine reaches the unwrap in a state where the value is known to be null. A path that
/// exists only when code changed a checked optional unseen does not count.
fn isNullOnSomePath(
    engine: *AnalysisEngine,
    cfg_node_idx: ids.CfgNodeId,
    unwrapped_node: u32,
    cfg: *const Cfg,
    path: AnalysisEngine.OperandPath,
) std.mem.Allocator.Error!bool {
    const var_id = engine.resolveVarIdFromExpr(unwrapped_node, cfg) orelse return false;
    for (engine.getGraph().nodes.items) |*exploded_node| {
        if (exploded_node.point.cfg != cfg or !cfg.hasSameCode(exploded_node.point.node_index, cfg_node_idx)) continue;
        if (exploded_node.point.kind != .pre) continue;

        var states = try engine.statesAtOperand(&exploded_node.state, path, cfg);
        defer states.deinit();
        for (states.list.items) |*state| {
            if (!state.needs_unseen_change and isKnownNull(state, var_id)) return true;
        }
    }
    return false;
}

fn isKnownNull(state: *const ProgramState, var_id: ids.VarId) bool {
    if (state.getVar(var_id)) |value| {
        if (value == .null_val) return true;
    }
    return state.hasNullConstraint(var_id);
}

fn holdsNonNull(state: *const ProgramState, var_id: ids.VarId) bool {
    if (state.getVar(var_id)) |value| switch (value) {
        .non_null, .concrete_int, .int_range, .concrete_bool => return true,
        .unknown, .null_val => {},
    };
    return state.hasNonNullConstraint(var_id);
}
