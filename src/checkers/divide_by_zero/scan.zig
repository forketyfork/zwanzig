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

const SiteKind = enum {
    division,
    modulo,
};

const Site = struct {
    ast_node: u32,
    numerator_node: u32,
    denominator_node: u32,
    kind: SiteKind,
};

/// What a state says about the divisor of a site.
const DivisorCheck = struct {
    engine: *AnalysisEngine,
    file: *const semantic_types.File,
    cfg: *const Cfg,
    divisor: u32,

    pub fn outcome(self: DivisorCheck, state: ?*const ProgramState) std.mem.Allocator.Error!path_verdict.Outcome {
        var evaluator: Evaluator = .{ .engine = self.engine, .file = self.file, .cfg = self.cfg, .state = state };
        defer evaluator.deinit();
        const divisor = try evaluator.valueOf(self.divisor);
        if (divisor.value() == 0) return .wrong;
        if (divisor.is_not_zero or !divisor.range.contains(0)) return .right;
        if (divisor.is_attained or divisor.fallback == 0) return .can_go_wrong;
        if (divisor.is_derived or divisor.is_combined) return .unknown;
        // A check that stops at zero allows it. `n < 10` says nothing about zero, and neither do
        // `n > -5` and `n < 5` together: another condition can rule out the value between them.
        const allows_zero = divisor.range.min == 0 or divisor.range.max == 0;
        return if (allows_zero) .can_go_wrong else .unknown;
    }
};

pub fn scanForZeroDivisors(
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

    var sites: std.ArrayList(Site) = .empty;
    defer sites.deinit(allocator);

    for (0..tags.len) |i| {
        const node = @as(u32, @intCast(i));
        if (!isInFunctionSubtree(node, fn_index, parent_map)) continue;
        if (ast_walk.isInsideTypeOfOperand(tree, node, parent_map)) continue;

        switch (tags[i]) {
            .div, .mod => {
                const pair = datas[i].node_and_node;
                try sites.append(allocator, .{
                    .ast_node = node,
                    .numerator_node = @intFromEnum(pair[0]),
                    .denominator_node = @intFromEnum(pair[1]),
                    .kind = if (tags[i] == .mod) .modulo else .division,
                });
            },
            .builtin_call,
            .builtin_call_comma,
            .builtin_call_two,
            .builtin_call_two_comma,
            => {
                const builtin_kind = builtinKind(tree, node) orelse continue;
                var params_buf: [2]std.zig.Ast.Node.Index = undefined;
                const params = tree.builtinCallParams(&params_buf, @enumFromInt(node)) orelse continue;
                if (params.len < 2) continue;
                try sites.append(allocator, .{
                    .ast_node = node,
                    .numerator_node = @intFromEnum(params[0]),
                    .denominator_node = @intFromEnum(params[1]),
                    .kind = builtin_kind,
                });
            },
            else => {},
        }
    }

    for (sites.items) |site| {
        if (reported.contains(site.ast_node)) continue;

        if (try isFloatDivision(engine, file, site)) continue;
        const verdict = try path_verdict.judge(engine, tree, parent_map, cfg, site.denominator_node, DivisorCheck{
            .engine = engine,
            .file = file,
            .cfg = cfg,
            .divisor = site.denominator_node,
        });
        if (verdict == .none) continue;
        try emitDiagnostic(src, allocator, diagnostics, tree, site, verdict == .definite);
        try reported.put(site.ast_node, {});
    }
}

/// A float divided by zero is not an error. An integer literal in a division with a float is one.
fn isFloatDivision(engine: *AnalysisEngine, file: *const semantic_types.File, site: Site) std.mem.Allocator.Error!bool {
    if (try engine.numbers.kindOf(file.expr(site.denominator_node)) == .float) return true;
    return try engine.numbers.kindOf(file.expr(site.numerator_node)) == .float;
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

fn builtinKind(tree: *const std.zig.Ast, node: u32) ?SiteKind {
    const token = tree.nodes.items(.main_token)[node];
    const token_tags = tree.tokens.items(.tag);
    if (token >= token_tags.len or token_tags[token] != .builtin) return null;

    const name = tree.tokenSlice(token);
    if (std.mem.eql(u8, name, "@divTrunc") or
        std.mem.eql(u8, name, "@divFloor") or
        std.mem.eql(u8, name, "@divExact"))
    {
        return .division;
    }

    if (std.mem.eql(u8, name, "@mod") or std.mem.eql(u8, name, "@rem")) {
        return .modulo;
    }

    return null;
}

fn emitDiagnostic(
    src: *Source,
    allocator: std.mem.Allocator,
    diagnostics: *std.ArrayList(Diagnostic),
    tree: *const std.zig.Ast,
    site: Site,
    is_definite: bool,
) CheckerError!void {
    const range = src.tokenRange(tree.nodes.items(.main_token)[site.ast_node]) catch return;
    const severity: checker_mod.Severity = if (is_definite) .err else .warning;
    const message: []const u8 = switch (site.kind) {
        .division => if (is_definite) "division by zero can panic at runtime" else "possible division by zero can panic at runtime",
        .modulo => if (is_definite) "modulo by zero can panic at runtime" else "possible modulo by zero can panic at runtime",
    };
    var diagnostic = Diagnostic.init(allocator, src.getFilePath(), "divide-by-zero-engine", severity, message, range) catch return;
    if (!is_definite) diagnostic.confidence = .possible;
    try diagnostics.append(allocator, diagnostic);
}
