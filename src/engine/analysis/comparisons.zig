const std = @import("std");
const ids = @import("../../ids.zig");
const Cfg = @import("../../cfg.zig").Cfg;
const numbers = @import("../../semantic/numbers.zig");
const ConditionVar = @import("var_resolution.zig").ConditionVar;
const constraints_mod = @import("../constraints.zig");
const Constraint = constraints_mod.Constraint;
const CompareOp = constraints_mod.CompareOp;

const Error = std.mem.Allocator.Error;

const Operand = union(enum) {
    null,
    int: i64,
    bool: bool,
    /// The name of an enum literal.
    tag: []const u8,
    variable: Variable,
    other,

    const Variable = struct {
        var_id: ids.VarId,
        node: u32,
        sharing: ConditionVar.Sharing,
        number: numbers.Kind,
        /// The operand is this variable plus `offset`.
        offset: i64 = 0,
    };
};

pub fn mixin(comptime _Engine: type) type {
    return struct {
        /// What `lhs <op> rhs` says. Null when it says nothing that a constraint can hold.
        pub fn comparisonFact(
            self: *_Engine,
            lhs_node: u32,
            op: CompareOp,
            rhs_node: u32,
            current_cfg: *const Cfg,
        ) Error!?Constraint {
            const lhs = try operandOf(self, lhs_node, current_cfg);
            const rhs = try operandOf(self, rhs_node, current_cfg);
            if (rhs == .int) if (try differenceOf(self, lhs_node, current_cfg)) |pair| return differenceFact(pair, op, rhs.int);
            if (lhs == .int) if (try differenceOf(self, rhs_node, current_cfg)) |pair| return differenceFact(pair, op.flip(), lhs.int);
            if (lhs == .variable) return variableFact(self, lhs.variable, op, rhs);
            if (rhs == .variable) return variableFact(self, rhs.variable, op.flip(), lhs);
            return null;
        }

        fn variableFact(self: *_Engine, variable: Operand.Variable, op: CompareOp, other: Operand) Error!?Constraint {
            const is_equality = op == .eq or op == .ne;
            switch (other) {
                .null => {
                    if (!is_equality or variable.offset != 0) return null;
                    return .{ .null_check = .{
                        .var_id = variable.var_id,
                        .is_null = op == .eq,
                        .weak = variable.sharing != .none,
                    } };
                },
                .int => |value| return limitFact(variable, op, value),
                .bool => |value| {
                    if (!is_equality or variable.sharing == .others) return null;
                    // An optional that is not `true` can be null.
                    if (op == .ne and !try isBool(self, variable.node)) return null;
                    return Constraint.boolCheck(variable.var_id, value == (op == .eq));
                },
                .tag => |name| {
                    if (!is_equality or variable.sharing == .others) return null;
                    return try tagFact(self, variable.var_id, variable.node, name, op == .eq);
                },
                .variable => |other_variable| {
                    // A pointee has the id of its pointer, so a relation could be about either.
                    if (variable.sharing != .none or other_variable.sharing != .none) return null;
                    const relation = relationOf(variable, op, other_variable) orelse return null;
                    return Constraint.varCompare(variable.var_id, relation, other_variable.var_id);
                },
                .other => return null,
            }
        }

        /// The fact that a variable is, or is not, the enum field `name`.
        pub fn tagFact(self: *_Engine, var_id: ids.VarId, var_node: u32, name: []const u8, is: bool) Error!Constraint {
            return .{ .tag_check = .{
                .var_id = var_id,
                .tag = Constraint.tagId(name),
                .is = is,
                .is_field = try isFieldOfType(self, var_node, name),
            } };
        }

        fn limitFact(variable: Operand.Variable, op: CompareOp, value: i64) ?Constraint {
            if (variable.sharing == .others) return null;
            const limit = std.math.sub(i64, value, variable.offset) catch return null;
            const var_id = variable.var_id;
            switch (variable.number) {
                .float => return null,
                // The value can be a float: one between 0 and 1 is more than 0 and less than 1.
                .other, .unknown => return switch (op) {
                    .eq, .ne => Constraint.intCompare(var_id, op, limit),
                    .lt, .gt => Constraint.intCompare(var_id, .ne, limit),
                    .le, .ge => null,
                },
                .int, .signed_int => {},
                .unsigned_int => switch (op) {
                    .ge => if (limit <= 0) return null,
                    .gt, .ne => if (limit < 0) return null,
                    .lt => if (limit <= 0) return Constraint.literalBool(false) else if (limit == 1) return Constraint.intCompare(var_id, .eq, 0),
                    .le => if (limit < 0) return Constraint.literalBool(false) else if (limit == 0) return Constraint.intCompare(var_id, .eq, 0),
                    .eq => if (limit < 0) return Constraint.literalBool(false),
                },
            }
            return Constraint.intCompare(var_id, op, limit);
        }

        /// How `lhs` without its offset relates to `rhs` without its offset when
        /// `lhs + a <op> rhs + b` holds. Null when that leaves every order possible.
        fn relationOf(lhs: Operand.Variable, op: CompareOp, rhs: Operand.Variable) ?CompareOp {
            if (lhs.number.isInt() and rhs.number.isInt()) {
                return orderOf(op, std.math.sub(i64, rhs.offset, lhs.offset) catch return null);
            }
            if (lhs.offset != 0 or rhs.offset != 0) return null;
            // `x != x` is true for a float that is not a number.
            if (lhs.number == .float or rhs.number == .float or lhs.var_id == rhs.var_id) return null;
            return switch (op) {
                .eq, .ne => op,
                .lt, .gt, .le, .ge => null,
            };
        }

        /// How `a` relates to `b` when `a - b <op> distance` holds for integers.
        fn orderOf(op: CompareOp, distance: i64) ?CompareOp {
            return switch (op) {
                .eq => switch (std.math.order(distance, 0)) {
                    .lt => .lt,
                    .eq => .eq,
                    .gt => .gt,
                },
                .ne => if (distance == 0) .ne else null,
                .lt => if (distance <= 0) .lt else if (distance == 1) .le else null,
                .le => if (distance < 0) .lt else if (distance == 0) .le else null,
                .gt => if (distance >= 0) .gt else if (distance == -1) .ge else null,
                .ge => if (distance > 0) .gt else if (distance == 0) .ge else null,
            };
        }

        const Difference = struct { minuend: Operand.Variable, subtrahend: Operand.Variable };

        /// The two variables of `a - b`, as in `s.len - i < 4`.
        fn differenceOf(self: *_Engine, operand_node: u32, current_cfg: *const Cfg) Error!?Difference {
            const src = self.source orelse return null;
            const tree = try src.ast();
            var node = operand_node;
            while (tree.nodes.items(.tag)[node] == .grouped_expression) {
                node = @intFromEnum(tree.nodes.items(.data)[node].node_and_token[0]);
            }
            if (tree.nodes.items(.tag)[node] != .sub) return null;
            const lhs_node, const rhs_node = tree.nodes.items(.data)[node].node_and_node;
            const lhs = try operandOf(self, @intFromEnum(lhs_node), current_cfg);
            const rhs = try operandOf(self, @intFromEnum(rhs_node), current_cfg);
            if (lhs != .variable or rhs != .variable) return null;
            return .{ .minuend = lhs.variable, .subtrahend = rhs.variable };
        }

        fn differenceFact(pair: Difference, op: CompareOp, value: i64) ?Constraint {
            const lhs = pair.minuend;
            const rhs = pair.subtrahend;
            if (!lhs.number.isInt() or !rhs.number.isInt()) return null;
            if (lhs.sharing != .none or rhs.sharing != .none) return null;
            // (lhs + a) - (rhs + b) <op> value
            const offset = std.math.sub(i64, rhs.offset, lhs.offset) catch return null;
            const relation = orderOf(op, std.math.add(i64, value, offset) catch return null) orelse return null;
            return Constraint.varCompare(lhs.var_id, relation, rhs.var_id);
        }

        fn operandOf(self: *_Engine, operand_node: u32, current_cfg: *const Cfg) Error!Operand {
            const src = self.source orelse return .other;
            const tree = try src.ast();
            const file = try src.semantics();
            var node = operand_node;
            while (tree.nodes.items(.tag)[node] == .grouped_expression) {
                node = @intFromEnum(tree.nodes.items(.data)[node].node_and_token[0]);
            }

            if (_Engine.literals.isNullLiteral(self, node)) return .null;
            if (_Engine.literals.evaluateLiteral(self, node)) |literal| {
                if (literal.toBool()) |value| return .{ .bool = value };
            }
            if (try self.numbers.constantOf(file.expr(node))) |value| return .{ .int = value };
            switch (tree.nodes.items(.tag)[node]) {
                .enum_literal => return .{ .tag = tree.tokenSlice(tree.nodes.items(.main_token)[node]) },
                .add, .sub => |tag| {
                    const lhs_node, const rhs_node = tree.nodes.items(.data)[node].node_and_node;
                    return offsetOperand(self, @intFromEnum(lhs_node), tag == .sub, @intFromEnum(rhs_node), current_cfg);
                },
                else => {},
            }
            const variable = try _Engine.var_resolution.resolveConditionVar(self, node, current_cfg) orelse return .other;
            return .{ .variable = .{
                .var_id = variable.var_id,
                .node = node,
                .sharing = variable.sharing,
                .number = try self.numbers.kindOf(file.expr(node)),
            } };
        }

        /// `x + 1` and `x - 1` are the variable `x` with an offset: where the code goes on, the
        /// operator did not overflow.
        fn offsetOperand(self: *_Engine, lhs_node: u32, is_sub: bool, rhs_node: u32, current_cfg: *const Cfg) Error!Operand {
            const lhs = try operandOf(self, lhs_node, current_cfg);
            const rhs = try operandOf(self, rhs_node, current_cfg);
            const base = if (lhs == .variable and rhs == .int)
                lhs.variable
            else if (!is_sub and lhs == .int and rhs == .variable)
                rhs.variable
            else
                return .other;
            if (!base.number.isInt()) return .other;

            const amount = if (rhs == .int) rhs.int else lhs.int;
            const signed_amount = if (is_sub) std.math.negate(amount) catch return .other else amount;
            var result = base;
            result.offset = std.math.add(i64, base.offset, signed_amount) catch return .other;
            return .{ .variable = result };
        }

        fn isBool(self: *_Engine, node: u32) Error!bool {
            const src = self.source orelse return false;
            const declared = (try src.semantics()).expr(node).declaredType() orelse return false;
            if (declared.tag() != .identifier) return false;
            const tree = declared.file.tree;
            return std.mem.eql(u8, tree.tokenSlice(tree.nodeMainToken(@enumFromInt(declared.node))), "bool");
        }

        fn isFieldOfType(self: *_Engine, node: u32, name: []const u8) Error!bool {
            const src = self.source orelse return false;
            const declared = (try src.semantics()).expr(node).declaredType() orelse return false;
            const container = declared.payloadType().container() orelse return false;
            return container.hasField(name);
        }
    };
}
