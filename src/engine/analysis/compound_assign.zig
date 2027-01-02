const std = @import("std");
const cfg_mod = @import("../../cfg.zig");
const Cfg = cfg_mod.Cfg;
const ids = @import("../../ids.zig");
const type_exprs = @import("../../analysis/type_exprs.zig");
const base = @import("../base.zig");
const EngineError = base.EngineError;
const int_arith = @import("../int_arith.zig");
const ProgramState = @import("../state.zig").ProgramState;
const AbstractValue = @import("../value.zig").AbstractValue;

pub fn mixin(comptime _Engine: type) type {
    return struct {
        /// The effect of `target op= operand` on the state, for `ast_node` that is a compound
        /// assignment; no effect for any other node. A local variable of a known integer type
        /// gets the computed value. Any other target loses its value, as in a plain assignment
        /// of a value that the engine does not evaluate. The path conditions on the target go
        /// in both cases: they were about the old value.
        pub fn applyCompoundAssign(self: *_Engine, state: *ProgramState, ast_node: u32, current_cfg: *const Cfg) EngineError!void {
            const src = self.source orelse return;
            const tree = src.ast() catch return;
            const tags = tree.nodes.items(.tag);
            if (ast_node >= tags.len) return;
            const operation = int_arith.Operation.fromAssignTag(tags[ast_node]) orelse return;

            const target_node = @intFromEnum(tree.nodes.items(.data)[ast_node].node_and_node[0]);
            if (_Engine.var_resolution.resolveAssignedPayloadHolder(self, target_node, current_cfg)) |holder| {
                return self.assignPayload(state, holder, current_cfg);
            }
            const target_var = _Engine.var_resolution.resolveAssignedVarId(self, target_node, current_cfg) orelse return;
            // `p += 1` moves the elements that `p[0]` and `p[i]` name.
            try _Engine.regions.forgetParts(self, state, target_var, current_cfg);

            const new_value = try computedValue(self, state, tree, operation, ast_node, target_var, current_cfg);
            if (new_value == .unknown) {
                try state.forgetVar(target_var);
                return;
            }
            try state.setVar(target_var, new_value);
            try state.dropConstraintsOn(target_var);
        }

        fn computedValue(
            self: *_Engine,
            state: *const ProgramState,
            tree: *const std.zig.Ast,
            operation: int_arith.Operation,
            assign_node: u32,
            target_var: ids.VarId,
            current_cfg: *const Cfg,
        ) EngineError!AbstractValue {
            const operands = tree.nodes.items(.data)[assign_node].node_and_node;
            const target_node = @intFromEnum(operands[0]);
            // A field, an element and a pointee share the id of their container, so only a
            // plain variable has a value of its own to compute from.
            if (tree.nodes.items(.tag)[target_node] != .identifier) return .unknown;
            const current_value = state.getVar(target_var) orelse return .unknown;
            const decl_info = _Engine.var_resolution.resolveDeclInfoFromIdentifier(self, target_node, current_cfg) orelse return .unknown;
            const operand_type = declaredIntType(tree, decl_info.decl_node) orelse return .unknown;
            if (try isRepeatedByLoop(self, tree, assign_node, decl_info.decl_node)) return .unknown;
            const operand_value = intOperandValue(self, state, tree, @intFromEnum(operands[1]), current_cfg);
            return int_arith.apply(operation, current_value, operand_value, operand_type);
        }

        /// True when a loop runs the assignment again on the same variable: the loop holds the
        /// assignment in its body or its continue expression, and the declaration is outside.
        /// Such a variable takes a new value on each iteration. The engine does not relate these
        /// values to the loop condition, so it does not follow them.
        fn isRepeatedByLoop(self: *_Engine, tree: *const std.zig.Ast, assign_node: u32, decl_node: u32) EngineError!bool {
            const parent_map = try self.getParentMap(tree);
            const tags = tree.nodes.items(.tag);
            var child = assign_node;
            var node = parent_map[child];
            while (node != 0) : ({
                child = node;
                node = parent_map[node];
            }) {
                switch (tags[node]) {
                    .fn_decl => return false,
                    .while_simple, .while_cont, .@"while" => {
                        const loop = tree.fullWhile(@enumFromInt(node)) orelse return false;
                        const in_else = if (loop.ast.else_expr.unwrap()) |else_expr| @intFromEnum(else_expr) == child else false;
                        if (!in_else and @intFromEnum(loop.ast.cond_expr) != child) return !isInside(parent_map, decl_node, node);
                    },
                    .for_simple, .@"for" => {
                        const loop = tree.fullFor(@enumFromInt(node)) orelse return false;
                        if (@intFromEnum(loop.ast.then_expr) == child) return !isInside(parent_map, decl_node, node);
                    },
                    else => {},
                }
            }
            return false;
        }

        fn isInside(parent_map: []const u32, node: u32, ancestor: u32) bool {
            var current = parent_map[node];
            while (current != 0) : (current = parent_map[current]) {
                if (current == ancestor) return true;
            }
            return false;
        }

        /// The integer type of a local variable, from its declaration: the type annotation, the
        /// type of an `@as` initializer, or `comptime_int` for an integer literal. Null when the
        /// declaration does not show that the variable is an integer; an alias can name a float.
        fn declaredIntType(tree: *const std.zig.Ast, decl_node: u32) ?int_arith.OperandType {
            const var_decl = tree.fullVarDecl(@enumFromInt(decl_node)) orelse return null;
            const tags = tree.nodes.items(.tag);

            const type_node = var_decl.ast.type_node.unwrap() orelse {
                const init_node = var_decl.ast.init_node.unwrap() orelse return null;
                if (tags[@intFromEnum(init_node)] == .number_literal) {
                    return if (isFloatLiteral(tree, @intFromEnum(init_node))) null else .unknown_width;
                }
                const builtin_name = type_exprs.builtinCallName(tree, @intFromEnum(init_node)) orelse return null;
                if (!std.mem.eql(u8, builtin_name, "@as")) return null;
                var params_buf: [2]std.zig.Ast.Node.Index = undefined;
                const params = tree.builtinCallParams(&params_buf, init_node) orelse return null;
                if (params.len < 2) return null;
                return intTypeFromTypeExpr(tree, @intFromEnum(params[0]));
            };
            return intTypeFromTypeExpr(tree, @intFromEnum(type_node));
        }

        fn intTypeFromTypeExpr(tree: *const std.zig.Ast, type_node: u32) ?int_arith.OperandType {
            if (tree.nodes.items(.tag)[type_node] != .identifier) return null;
            const name = tree.tokenSlice(tree.nodes.items(.main_token)[type_node]);
            if (int_arith.OperandType.fromPrimitiveName(name)) |operand_type| return operand_type;
            if (isIntegerTypeOfOtherWidth(name)) return .unknown_width;
            return null;
        }

        /// True for the primitive integer types whose width is beyond 64 bits, depends on the
        /// target ABI, or has no limit.
        fn isIntegerTypeOfOtherWidth(name: []const u8) bool {
            if (std.mem.eql(u8, name, "comptime_int")) return true;
            if (std.mem.startsWith(u8, name, "c_")) return !std.mem.eql(u8, name, "c_longdouble");
            if (name.len < 2 or (name[0] != 'u' and name[0] != 'i')) return false;
            for (name[1..]) |c| {
                if (!std.ascii.isDigit(c)) return false;
            }
            return true;
        }

        fn isFloatLiteral(tree: *const std.zig.Ast, node: u32) bool {
            const text = tree.tokenSlice(tree.nodes.items(.main_token)[node]);
            const is_hex = std.mem.startsWith(u8, text, "0x") or std.mem.startsWith(u8, text, "0X");
            for (text) |c| {
                switch (c) {
                    '.', 'p', 'P' => return true,
                    'e', 'E' => if (!is_hex) return true,
                    else => {},
                }
            }
            return false;
        }

        /// The value of the right-hand side: an integer literal, or a local variable whose
        /// integer value the state knows.
        fn intOperandValue(self: *_Engine, state: *const ProgramState, tree: *const std.zig.Ast, operand_node: u32, current_cfg: *const Cfg) AbstractValue {
            const tags = tree.nodes.items(.tag);
            var node = operand_node;
            while (node < tags.len and tags[node] == .grouped_expression) {
                node = @intFromEnum(tree.nodes.items(.data)[node].node_and_token[0]);
            }
            if (node >= tags.len) return .unknown;

            const value: AbstractValue = switch (tags[node]) {
                .identifier => blk: {
                    const var_id = _Engine.var_resolution.resolveVarIdFromIdentifier(self, node, current_cfg) orelse break :blk .unknown;
                    break :blk state.getVar(var_id) orelse .unknown;
                },
                else => _Engine.literals.evaluateLiteral(self, node) orelse .unknown,
            };
            return switch (value) {
                .concrete_int, .int_range => value,
                .unknown, .null_val, .non_null, .concrete_bool => .unknown,
            };
        }
    };
}
