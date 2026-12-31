const std = @import("std");
const ast_walk = @import("../../ast_walk.zig");
const checker_mod = @import("../../checker.zig");
const CheckerError = checker_mod.CheckerError;
const Diagnostic = checker_mod.Diagnostic;
const Source = @import("../../source.zig").Source;
const ids = @import("../../ids.zig");
const cfg_mod = @import("../../cfg.zig");
const Cfg = cfg_mod.Cfg;
const engine_mod = @import("../../engine.zig");
const AnalysisEngine = engine_mod.AnalysisEngine;
const ProgramState = @import("../../engine/state.zig").ProgramState;
const semantic_types = @import("../../semantic/types.zig");
const Evaluator = @import("../path_values.zig").Evaluator;
const path_verdict = @import("../path_verdict.zig");

const BoundsSite = struct {
    ast_node: u32,
    array_or_slice_node: u32,
    index_node: u32,
};

/// What a state says about the index of a site.
const IndexCheck = struct {
    engine: *AnalysisEngine,
    file: *const semantic_types.File,
    cfg: *const Cfg,
    parent_map: []const u32,
    site: BoundsSite,

    pub fn outcome(self: IndexCheck, state: ?*const ProgramState) std.mem.Allocator.Error!path_verdict.Outcome {
        var evaluator: Evaluator = .{ .engine = self.engine, .file = self.file, .cfg = self.cfg, .state = state };
        defer evaluator.deinit();
        const has_sentinel = evaluator.hasSentinel(self.site.array_or_slice_node);
        const relation = try evaluator.relationToLength(self.site.index_node, self.site.array_or_slice_node);
        if (relation) |known| switch (known) {
            .lt => return .right,
            .eq, .ge => return if (has_sentinel == false) .wrong else .unknown,
            // The check allows the index that is one too large.
            .le => return if (has_sentinel == false) .can_go_wrong else .unknown,
            // `i >= s.len` where a loop ends, and `i != s.len` after it: the code took care of the
            // length, and the index does not pass it.
            .gt, .ne => {},
        };

        const index = try evaluator.valueOf(self.site.index_node);
        const length = try evaluator.lengthOf(self.site.array_or_slice_node);
        if (!index.isKnown() or !length.isKnown()) return .unknown;
        const is_unsigned = try self.engine.numbers.kindOf(self.file.expr(self.site.index_node)) == .unsigned_int;
        // An unsigned index is not negative: its computation overflows first.
        const lowest: ?i64 = if (is_unsigned) @max(index.range.min orelse 0, 0) else index.range.min;
        const highest: ?i64 = index.range.max;
        if (highest != null and highest.? < 0) return if (is_unsigned) .unknown else .wrong;

        const is_evidence = index.is_attained or !index.is_computed;

        if (length.range.max) |longest| if (!length.is_derived) {
            if (lowest != null and lowest.? >= longest) return if (lowest.? == longest and has_sentinel != false) .unknown else .wrong;
            if (is_evidence and highest != null and highest.? >= longest) return .can_go_wrong;
        };
        if (index.is_attained and lowest != null and lowest.? < 0) return .can_go_wrong;
        const shortest = length.range.min orelse return .unknown;
        const last_index = highest orelse return .unknown;
        if (last_index < shortest or (last_index == shortest and relation == .ne)) return .right;
        if (!is_evidence) return .unknown;
        if (length.is_attained) return .can_go_wrong;
        // `if (s.len >= 16) s[16]`: the check around the access allows the length for which the index
        // is one too large. Another check, or a larger index, is no evidence: the source can know
        // more about the length than it checks.
        const site = self.site;
        const is_constant = try self.engine.numbers.constantOf(self.file.expr(site.index_node)) != null;
        if (!is_constant or last_index != shortest or has_sentinel == true) return .unknown;
        const is_allowed = try evaluator.isLengthAllowedByEnclosingIf(self.parent_map, site.ast_node, site.array_or_slice_node, last_index);
        return if (is_allowed) .can_go_wrong else .unknown;
    }
};

pub fn scanForBoundsViolations(
    src: *Source,
    allocator: std.mem.Allocator,
    diagnostics: *std.ArrayList(Diagnostic),
    tree: *const std.zig.Ast,
    engine: *AnalysisEngine,
    cfg: *const Cfg,
    fn_node: ids.AstNodeId,
    reported: *std.AutoHashMap(u32, void),
) CheckerError!void {
    const file = try src.semantics();
    const tags = tree.nodes.items(.tag);
    const datas = tree.nodes.items(.data);

    const fn_index = ids.astIndex(fn_node);
    if (fn_index >= tags.len) return;

    const parent_map = try allocator.alloc(u32, tags.len);
    defer allocator.free(parent_map);
    @memset(parent_map, 0);
    ast_walk.fillParentMap(tree, fn_index, parent_map);

    var sites: std.ArrayList(BoundsSite) = .empty;
    defer sites.deinit(allocator);

    // Find all array/slice access sites
    for (0..tags.len) |i| {
        const node = @as(u32, @intCast(i));
        if (!isInFunctionSubtree(node, fn_index, parent_map)) continue;
        if (ast_walk.isInsideTypeOfOperand(tree, node, parent_map)) continue;

        if (tags[i] == .array_access) {
            const pair = datas[i].node_and_node;
            try sites.append(allocator, .{
                .ast_node = node,
                .array_or_slice_node = @intFromEnum(pair[0]),
                .index_node = @intFromEnum(pair[1]),
            });
        }
    }

    for (sites.items) |site| {
        if (reported.contains(site.ast_node)) continue;

        const verdict = try path_verdict.judge(engine, tree, parent_map, cfg, site.index_node, IndexCheck{
            .engine = engine,
            .file = file,
            .cfg = cfg,
            .parent_map = parent_map,
            .site = site,
        });
        if (verdict == .none) continue;
        try emitDiagnostic(src, allocator, diagnostics, tree, site, verdict == .definite);
        try reported.put(site.ast_node, {});
    }
}

fn isInFunctionSubtree(node: u32, fn_index: u32, parent_map: []const u32) bool {
    if (node == fn_index) return true;
    if (node >= parent_map.len) return false;

    var current = node;
    var depth: u32 = 0;
    while (depth < 256 and current < parent_map.len) : (depth += 1) {
        const parent = parent_map[current];
        if (parent == 0) return false;
        if (parent == fn_index) return true;
        current = parent;
    }

    return false;
}

fn emitDiagnostic(
    src: *Source,
    allocator: std.mem.Allocator,
    diagnostics: *std.ArrayList(Diagnostic),
    tree: *const std.zig.Ast,
    site: BoundsSite,
    is_definite: bool,
) CheckerError!void {
    // From the `[` of the index or slice to its `]`.
    const token = tree.nodes.items(.main_token)[site.ast_node];
    const range = src.tokensRange(token, tree.lastToken(@enumFromInt(site.ast_node))) catch return;

    const message = if (is_definite)
        "Array/slice index is definitely out of bounds"
    else
        "Array/slice index may be out of bounds";

    var diag = try Diagnostic.init(allocator, src.getFilePath(), "slice-bounds-engine", .err, message, range);
    if (!is_definite) diag.confidence = .possible;
    try diagnostics.append(allocator, diag);
}
