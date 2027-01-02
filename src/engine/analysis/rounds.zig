//! Counts the rounds of a `for`, as `while (i < items.len) : (i += 1)` does in the source. The count
//! is 0 where the code enters the loop. In the body it is less than the length of each input, and
//! where the loop ends it is that length. So a loop over an array with elements runs, and two loops
//! over the same slice both run or both do not.

const std = @import("std");
const ids = @import("../../ids.zig");
const cfg_mod = @import("../../cfg.zig");
const Cfg = cfg_mod.Cfg;
const CfgEdge = cfg_mod.CfgEdge;
const Constraint = @import("../constraints.zig").Constraint;
const CompareOp = @import("../constraints.zig").CompareOp;
const ProgramState = @import("../state.zig").ProgramState;
const Error = std.mem.Allocator.Error;
const Evaluator = @import("../../checkers/path_values.zig").Evaluator;

pub fn mixin(comptime _Engine: type) type {
    return struct {
        pub const Length = union(enum) { known: i64, variable: ids.VarId };

        /// The variable that counts the rounds of the loop. No source names it.
        pub fn roundVar(for_node: u32) ids.VarId {
            return ids.roundVarId(for_node);
        }

        /// The loop that starts at the node, when it is a `for` with an input whose length can matter.
        pub fn countedLoop(self: *_Engine, cfg: *const Cfg, node_index: ids.CfgNodeId) Error!?u32 {
            const node = cfg.getNode(node_index) orelse return null;
            if (node.ir_node.tag != .loop_header) return null;
            const ast_node = node.ir_node.ast_node orelse return null;
            const visibility = (try _Engine.scopes.visibilityIn(self, cfg)) orelse return null;
            return if (visibility.rounds.contains(roundVar(ast_node))) ast_node else null;
        }

        /// The code comes to the start of the loop, for the first time or again.
        pub fn startRound(state: *ProgramState, for_node: u32, edge: CfgEdge) Error!void {
            const count = roundVar(for_node);
            try state.forgetVar(count);
            if (edge.kind == .loop_back) {
                try state.setVar(count, .unknown);
                try state.addConstraint(Constraint.intCompare(count, .ge, 1));
            } else {
                try state.setVar(count, .{ .concrete_int = 0 });
            }
        }

        /// What the inputs say about the count, in the body (`.lt`) or behind the loop (`.eq`).
        pub fn appendFacts(
            self: *_Engine,
            arena: std.mem.Allocator,
            facts: *std.ArrayList(Constraint),
            for_node: u32,
            op: CompareOp,
            cfg: *const Cfg,
        ) Error!void {
            const src = self.source orelse return;
            const full_for = (try src.ast()).fullFor(@enumFromInt(for_node)) orelse return;
            const count = roundVar(for_node);
            for (full_for.ast.inputs) |input| {
                try facts.append(arena, switch (try lengthOf(self, @intFromEnum(input), cfg) orelse continue) {
                    .known => |length| Constraint.intCompare(count, op, length),
                    .variable => |length_var| Constraint.varCompare(count, op, length_var),
                });
            }
        }

        /// The length of an input. Null for an open range, and when the source does not name the input.
        pub fn lengthOf(self: *_Engine, input: u32, cfg: *const Cfg) Error!?Length {
            const src = self.source orelse return null;
            const tree = try src.ast();
            const file = try src.semantics();
            var evaluator: Evaluator = .{ .engine = self, .file = file, .cfg = cfg, .state = null };
            defer evaluator.deinit();
            if (tree.nodeTag(@enumFromInt(input)) == .for_range) {
                const start, const open_end = tree.nodeData(@enumFromInt(input)).node_and_opt_node;
                const end = @intFromEnum(open_end.unwrap() orelse return null);
                if ((try evaluator.valueOf(@intFromEnum(start))).value() != 0) return null;
                if ((try evaluator.valueOf(end)).value()) |length| return .{ .known = length };
                const variable = try _Engine.var_resolution.resolveConditionVar(self, end, cfg) orelse return null;
                return if (variable.sharing == .none) .{ .variable = variable.var_id } else null;
            }
            if ((try evaluator.lengthOf(input)).value()) |length| return .{ .known = length };

            var named = input;
            while (true) named = switch (tree.nodeTag(@enumFromInt(named))) {
                .grouped_expression => @intFromEnum(tree.nodeData(@enumFromInt(named)).node_and_token[0]),
                .address_of => @intFromEnum(tree.nodeData(@enumFromInt(named)).node),
                .identifier, .field_access => break,
                else => return null,
            };
            const variable = try _Engine.var_resolution.resolveConditionVar(self, named, cfg) orelse return null;
            if (variable.sharing != .none) return null;
            const resolution = _Engine.var_resolution;
            return .{ .variable = resolution.combineFieldAccessId(variable.var_id, resolution.hashFieldName("len")) };
        }
    };
}
