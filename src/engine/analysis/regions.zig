//! Keeps the resource states of the store in step with the values of the variables. The state of
//! `node.name` belongs to the value that `node` had, so it goes away when `node` or `node.name`
//! gets another value, and it is unknown after a call that can change `node`.

const std = @import("std");
const ast_walk = @import("../../ast_walk.zig");
const ids = @import("../../ids.zig");
const Cfg = @import("../../cfg.zig").Cfg;
const ProgramState = @import("../state.zig").ProgramState;
const EngineError = @import("../base.zig").EngineError;
const var_resolution_mod = @import("var_resolution.zig");

pub fn mixin(comptime _Engine: type) type {
    return struct {
        /// The variable gets another value. Aliases keep the resource that it named.
        pub fn rebind(self: *_Engine, state: *ProgramState, var_id: ids.VarId, current_cfg: *const Cfg) EngineError!void {
            const parts = (try _Engine.var_resolution.fieldVarsOf(self, current_cfg)) orelse {
                state.resetRegion(var_id);
                return;
            };
            for (parts.of(var_id)) |part| state.resetRegion(part);
            state.resetRegion(var_id);
        }

        /// The field, element or pointee `target_node` gets another value. A target that the source
        /// does not tell apart, such as `list[i]`, can be every part of the value that holds it.
        pub fn rebindTarget(self: *_Engine, state: *ProgramState, target_node: u32, current_cfg: *const Cfg) EngineError!void {
            const src = self.source orelse return;
            const tree = src.ast() catch return;
            const holds_unnamed_parts = tree.nodes.items(.tag)[target_node] == .deref;
            if (_Engine.var_resolution.resolveResourceVar(self, target_node, current_cfg)) |target_var| {
                try rebind(self, state, target_var, current_cfg);
                if (!holds_unnamed_parts) return;
            }

            var current = target_node;
            while (var_resolution_mod.innerExpr(tree, current)) |inner| : (current = inner) {
                const holder_var = _Engine.var_resolution.resolveResourceVar(self, inner, current_cfg) orelse continue;
                const parts = (try _Engine.var_resolution.fieldVarsOf(self, current_cfg)) orelse return;
                for (parts.of(holder_var)) |part| state.resetRegion(part);
                return;
            }
        }

        /// True when `part` is a field, an element or a pointee of the variable.
        pub fn isPartOf(self: *_Engine, part: ids.VarId, var_id: ids.VarId, current_cfg: *const Cfg) EngineError!bool {
            const parts = (try _Engine.var_resolution.fieldVarsOf(self, current_cfg)) orelse return false;
            return std.mem.indexOfScalar(ids.VarId, parts.of(var_id), part) != null;
        }

        /// A function can give another value to the parts of what it gets, so a part that was
        /// released before the call may name another resource after it.
        pub fn forgetPassedToCalls(self: *_Engine, state: *ProgramState, expr_node: u32, current_cfg: *const Cfg) EngineError!void {
            const src = self.source orelse return;
            const tree = src.ast() catch return;
            var visitor: PassedValues = .{ .engine = self, .state = state, .cfg = current_cfg };
            try ast_walk.walk(PassedValues, tree, expr_node, &visitor);
        }

        const PassedValues = struct {
            engine: *_Engine,
            state: *ProgramState,
            cfg: *const Cfg,
            stop: bool = false,

            pub fn visit(visitor: *PassedValues, tree: *const std.zig.Ast, node: u32, tag: std.zig.Ast.Node.Tag) EngineError!void {
                switch (tag) {
                    .call, .call_comma, .call_one, .call_one_comma => {},
                    else => return,
                }
                var buffer: [1]std.zig.Ast.Node.Index = undefined;
                const call = tree.fullCall(&buffer, @enumFromInt(node)) orelse return;
                if (tree.nodeTag(call.ast.fn_expr) == .field_access) {
                    try visitor.forgetParts(@intFromEnum(tree.nodeData(call.ast.fn_expr).node_and_token[0]));
                }
                for (call.ast.params) |param| try visitor.forgetParts(@intFromEnum(param));
            }

            fn forgetParts(visitor: *PassedValues, value_node: u32) EngineError!void {
                const self = visitor.engine;
                const var_id = _Engine.var_resolution.resolveResourceVar(self, value_node, visitor.cfg) orelse return;
                const parts = (try _Engine.var_resolution.fieldVarsOf(self, visitor.cfg)) orelse return;
                for (parts.of(var_id)) |part| {
                    switch (visitor.state.getRegionState(part) orelse continue) {
                        .freed, .closed => visitor.state.resetRegion(part),
                        .unknown, .allocated, .open, .non_allocated => {},
                    }
                }
            }
        };
    };
}
