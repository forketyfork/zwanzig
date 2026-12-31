//! Keeps the resource states of the store in step with the values of the variables. The state of
//! `node.name` belongs to the value that `node` had, so it goes away when `node` or `node.name`
//! gets another value, and it is unknown after a call that can change `node`.

const std = @import("std");
const ast_walk = @import("../../ast_walk.zig");
const ids = @import("../../ids.zig");
const Cfg = @import("../../cfg.zig").Cfg;
const ProgramState = @import("../state.zig").ProgramState;
const EngineError = @import("../base.zig").EngineError;
const carried_values = @import("../../semantic/carried_values.zig");
const argument_use = @import("../../semantic/argument_use.zig");
const var_resolution_mod = @import("var_resolution.zig");

pub fn mixin(comptime _Engine: type) type {
    return struct {
        /// The variable gets another value. Aliases keep the resource that it named.
        pub fn rebind(self: *_Engine, state: *ProgramState, var_id: ids.VarId, current_cfg: *const Cfg) EngineError!void {
            try forgetParts(self, state, var_id, current_cfg);
            state.resetRegion(var_id);
        }

        /// The fields, elements and pointees of the variable get other values.
        pub fn forgetParts(self: *_Engine, state: *ProgramState, var_id: ids.VarId, current_cfg: *const Cfg) EngineError!void {
            const parts = (try _Engine.var_resolution.fieldVarsOf(self, current_cfg)) orelse return;
            for (parts.of(var_id)) |part| state.resetRegion(part);
        }

        /// `&buf[i]` and `x.ptr` can lead back to the whole allocation, and the engine does not
        /// follow the pointer, so a resource that the expression points into has an unknown state.
        pub fn forgetPointedInto(self: *_Engine, state: *ProgramState, expr_node: u32, current_cfg: *const Cfg) EngineError!void {
            const src = self.source orelse return;
            const tree = src.ast() catch return;
            var is_pointer_into = false;
            var current = expr_node;
            while (true) {
                if (carried_values.castOperand((try src.semantics()).expr(current))) |operand| {
                    current = operand.node;
                    continue;
                }
                switch (tree.nodeTag(@enumFromInt(current))) {
                    .address_of => is_pointer_into = true,
                    .field_access => {
                        const name_token = tree.nodeData(@enumFromInt(current)).node_and_token[1];
                        const may_be_memory = std.mem.eql(u8, tree.tokenSlice(name_token), "ptr") and
                            _Engine.var_resolution.resolveResourceVar(self, current, current_cfg) == null;
                        if (may_be_memory) is_pointer_into = true;
                    },
                    else => {},
                }
                const inner = var_resolution_mod.innerExpr(tree, current) orelse return;
                const is_part = switch (tree.nodeTag(@enumFromInt(current))) {
                    .field_access, .array_access => true,
                    else => false,
                };
                current = inner;
                if (!is_pointer_into or !is_part) continue;
                const holder_var = _Engine.var_resolution.resolveResourceVar(self, inner, current_cfg) orelse continue;
                if (state.getRegionState(holder_var) == .allocated) try state.trackUnknown(holder_var);
            }
        }

        /// The field, element or pointee `target_node` gets another value. A target that the source
        /// does not tell apart, such as `list[i]`, can be every part of the value that holds it.
        pub fn rebindTarget(self: *_Engine, state: *ProgramState, target_node: u32, current_cfg: *const Cfg) EngineError!void {
            const src = self.source orelse return;
            const tree = src.ast() catch return;
            // `list[j]` can be the element that `list[i]` names.
            const holds_unnamed_parts = switch (tree.nodes.items(.tag)[target_node]) {
                .deref, .array_access => true,
                else => false,
            };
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

        /// A pointer to the variable or field was given away, so it can have a new value.
        fn forgetAddressTaken(self: *_Engine, state: *ProgramState, target_node: u32, current_cfg: *const Cfg) EngineError!void {
            const var_id = _Engine.var_resolution.resolveResourceVar(self, target_node, current_cfg) orelse return;
            switch (state.getRegionState(var_id) orelse return) {
                .freed, .closed => state.resetRegion(var_id),
                .unknown, .allocated, .open, .non_allocated => {},
            }
        }

        /// True when `part` is a field, an element or a pointee of the variable.
        pub fn isPartOf(self: *_Engine, part: ids.VarId, var_id: ids.VarId, current_cfg: *const Cfg) EngineError!bool {
            const parts = (try _Engine.var_resolution.fieldVarsOf(self, current_cfg)) orelse return false;
            return std.mem.indexOfScalar(ids.VarId, parts.of(var_id), part) != null;
        }

        /// Applies the effects of the calls in the expression. Resources may move to the function.
        /// It can also give another value to the parts of what it gets, so a part that was released
        /// before the call may name another resource after it.
        pub fn applyCalls(self: *_Engine, state: *ProgramState, expr_node: u32, current_cfg: *const Cfg) EngineError!void {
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
                    .builtin_call, .builtin_call_comma, .builtin_call_two, .builtin_call_two_comma => {
                        if (!argument_use.isStoringBuiltin(tree, node)) return;
                        var builtin_buffer: [2]std.zig.Ast.Node.Index = undefined;
                        const params = tree.builtinCallParams(&builtin_buffer, @enumFromInt(node)) orelse return;
                        for (params) |param| {
                            try _Engine.ownership.markEscapedInExpr(visitor.engine, visitor.state, @intFromEnum(param), visitor.cfg);
                        }
                        return;
                    },
                    .address_of => return forgetAddressTaken(
                        visitor.engine,
                        visitor.state,
                        @intFromEnum(tree.nodeData(@enumFromInt(node)).node),
                        visitor.cfg,
                    ),
                    else => return,
                }
                var buffer: [1]std.zig.Ast.Node.Index = undefined;
                const call = tree.fullCall(&buffer, @enumFromInt(node)) orelse return;
                try _Engine.ownership.passToCall(visitor.engine, visitor.state, node, visitor.cfg);
                if (tree.nodeTag(call.ast.fn_expr) == .field_access) {
                    try visitor.forgetReleasedParts(@intFromEnum(tree.nodeData(call.ast.fn_expr).node_and_token[0]));
                }
                for (call.ast.params) |param| try visitor.forgetReleasedParts(@intFromEnum(param));
            }

            fn forgetReleasedParts(visitor: *PassedValues, value_node: u32) EngineError!void {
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
