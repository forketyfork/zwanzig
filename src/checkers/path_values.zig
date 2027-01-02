//! What a checker can say about an integer, or about the length of an array, where a state of the
//! program is.

const std = @import("std");
const control_flow = @import("../analysis/control_flow.zig");
const type_exprs = @import("../analysis/type_exprs.zig");
const Cfg = @import("../cfg.zig").Cfg;
const AnalysisEngine = @import("../engine.zig").AnalysisEngine;
const constraints_mod = @import("../engine/constraints.zig");
const ProgramState = @import("../engine/state.zig").ProgramState;
const ids = @import("../ids.zig");
const ResolutionStack = @import("../resolution_stack.zig").ResolutionStack;
const semantic_types = @import("../semantic/types.zig");

const Ast = std.zig.Ast;
const Range = constraints_mod.Range;
const CompareOp = constraints_mod.CompareOp;
const Error = std.mem.Allocator.Error;

pub const Estimate = struct {
    range: Range = .{},
    /// The variable had each end of the range as its value on some path. Otherwise the range comes
    /// from checks: `n < 10` says that 9 is allowed, and nothing about 0.
    is_attained: bool = false,
    is_not_zero: bool = false,
    /// The expression is more than a variable or a constant. A limit of the variable says little
    /// about it: in `while (i < 18) : (i += 2)`, `i + 1` is below 18 too.
    is_computed: bool = false,
    /// A limit follows from the value of another variable. After `while (i < n)`, `n` is at most 0
    /// on the path where the loop ends at once and `i` is still 0. Such a limit rules values out,
    /// and is no reason to think that one occurs: every loop has this path.
    is_derived: bool = false,
    /// Two variables give the value. The limits of each say little about both together: with
    /// `lo >= 0`, `hi <= 100` and `lo < hi`, `hi - lo` is never 0.
    is_combined: bool = false,
    /// A value that it has when an optional is null: 0 for `x orelse 0`.
    fallback: ?i64 = null,

    pub fn constant(known: i64) Estimate {
        return .{ .range = .{ .min = known, .max = known }, .is_attained = true, .is_not_zero = known != 0 };
    }

    pub fn value(self: Estimate) ?i64 {
        const min = self.range.min orelse return null;
        return if (self.range.isSingle(min)) min else null;
    }

    pub fn isKnown(self: Estimate) bool {
        return self.range.min != null or self.range.max != null or self.is_not_zero;
    }
};

/// Evaluates expressions in a state, and follows the initializers of constants. `state` is null
/// for an expression that the engine has no state for.
pub const Evaluator = struct {
    engine: *AnalysisEngine,
    file: *const semantic_types.File,
    cfg: *const Cfg,
    state: ?*const ProgramState,
    open: OpenQuestions = .{},
    /// The answers for the initializers of constants. Without them, a constant that names the one
    /// before it twice would double the work at each step.
    initializer_answers: std.AutoHashMapUnmanaged(Question, Estimate) = .empty,

    const Question = struct {
        node: u32,
        asks_for: enum { value, length },
    };
    const OpenQuestions = ResolutionStack(Question, 256);

    pub fn deinit(self: *Evaluator) void {
        self.initializer_answers.deinit(self.engine.allocator);
    }

    pub fn valueOf(self: *Evaluator, node: u32) Error!Estimate {
        const tree = self.file.tree;
        const datas = tree.nodes.items(.data);
        if (try self.engine.numbers.constantOf(self.file.expr(node))) |known| return .constant(known);

        var frame: OpenQuestions.Frame = undefined;
        if (!self.open.enter(&frame, .{ .node = node, .asks_for = .value })) return .{};
        defer self.open.leave(&frame);

        const from_state = try self.valueInState(node);
        if (from_state.isKnown()) return from_state;

        switch (tree.nodes.items(.tag)[node]) {
            .identifier => return self.valueOfConst(node),
            .grouped_expression, .unwrap_optional => return self.valueOf(@intFromEnum(datas[node].node_and_token[0])),
            .@"try" => return self.valueOf(@intFromEnum(datas[node].node)),
            .negation => return negated(try self.valueOf(@intFromEnum(datas[node].node))),
            // An error union that is not known can hold a value as well as none.
            .@"catch" => return self.valueOf(@intFromEnum(datas[node].node_and_node[0])),
            .@"orelse" => {
                const optional, const other = datas[node].node_and_node;
                switch (try self.nullnessOf(@intFromEnum(optional))) {
                    .null => return self.valueOf(@intFromEnum(other)),
                    .non_null => return self.valueOf(@intFromEnum(optional)),
                    .unknown => {},
                }
                const payload = try self.valueOf(@intFromEnum(optional));
                if (control_flow.neverYieldsValue(tree, @intFromEnum(other))) return payload;
                return eitherOf(payload, try self.valueOf(@intFromEnum(other)));
            },
            .add, .sub, .mul, .div, .mod => |tag| {
                const lhs, const rhs = datas[node].node_and_node;
                return arithmetic(tag, try self.valueOf(@intFromEnum(lhs)), try self.valueOf(@intFromEnum(rhs)));
            },
            .field_access => {
                const base, const name_token = datas[node].node_and_token;
                if (!std.mem.eql(u8, tree.tokenSlice(name_token), "len")) return .{};
                return self.lengthOf(@intFromEnum(base));
            },
            .builtin_call, .builtin_call_comma, .builtin_call_two, .builtin_call_two_comma => {
                const name = type_exprs.builtinCallName(tree, node) orelse return .{};
                var buffer: [2]Ast.Node.Index = undefined;
                const params = tree.builtinCallParams(&buffer, @enumFromInt(node)) orelse return .{};
                if (std.mem.eql(u8, name, "@as")) {
                    return if (params.len == 2) self.valueOf(@intFromEnum(params[1])) else .{};
                }
                if (params.len != 1) return .{};
                const operand = @intFromEnum(params[0]);
                if (std.mem.eql(u8, name, "@intCast") or std.mem.eql(u8, name, "@enumFromInt")) return self.valueOf(operand);
                // Zero stays zero. Another value can become a different one, unless it is a signed
                // value that is not negative.
                if (std.mem.eql(u8, name, "@truncate")) {
                    const value = try self.valueOf(operand);
                    return if (value.value() == 0) value else .{};
                }
                if (std.mem.eql(u8, name, "@bitCast")) {
                    const value = try self.valueOf(operand);
                    const is_positive = value.range.min != null and value.range.min.? >= 0;
                    if (value.value() == 0) return value;
                    if (is_positive and try self.engine.numbers.kindOf(self.file.expr(operand)) == .signed_int) return value;
                    return .{ .is_not_zero = value.is_not_zero };
                }
                return .{};
            },
            else => return .{},
        }
    }

    fn nullnessOf(self: *Evaluator, optional: u32) Error!enum { null, non_null, unknown } {
        if (isNull(self.file.tree, @enumFromInt(optional))) return .null;
        const state = self.state orelse return .unknown;
        const variable = try AnalysisEngine.var_resolution.resolveConditionVar(self.engine, optional, self.cfg) orelse return .unknown;
        if (variable.sharing != .none) return .unknown;
        if (state.getVar(variable.var_id)) |value| switch (value) {
            .null_val => return .null,
            .non_null, .concrete_int, .int_range, .concrete_bool => return .non_null,
            .unknown => {},
        };
        if (state.hasNullConstraint(variable.var_id)) return .null;
        return if (state.hasNonNullConstraint(variable.var_id)) .non_null else .unknown;
    }

    /// What the state knows about the variable that the expression names.
    fn valueInState(self: *Evaluator, node: u32) Error!Estimate {
        const state = self.state orelse return .{};
        const variable = try AnalysisEngine.var_resolution.resolveConditionVar(self.engine, node, self.cfg) orelse return .{};
        if (variable.sharing == .others) return .{};
        const is_attained = if (state.getVar(variable.var_id)) |known| switch (known) {
            .concrete_int, .int_range => true,
            .unknown, .null_val, .non_null, .concrete_bool => false,
        } else false;
        // A check of a value that can be a float, or that is not a number, says nothing here.
        if (!is_attained and !(try self.engine.numbers.kindOf(self.file.expr(node))).isInt()) return .{};
        const range = state.constraints.get().knownRange(variable.var_id, state.env.get());
        return .{
            .range = range,
            .is_attained = is_attained or (range.min != null and range.isSingle(range.min.?)),
            .is_not_zero = !range.contains(0) or state.constraints.get().excludes(variable.var_id, 0),
            .is_derived = !std.meta.eql(range, state.constraints.get().directRange(variable.var_id, state.env.get())),
        };
    }

    /// The value of a `const`. Its initializer ran in another state, so what it names counts only
    /// when it cannot have changed since.
    fn valueOfConst(self: *Evaluator, identifier: u32) Error!Estimate {
        const decl = self.file.varDeclOf(identifier) orelse return .{};
        if (!self.file.isConst(decl)) return .{};
        const init_node = @intFromEnum(decl.ast.init_node.unwrap() orelse return .{});
        const outer_state = self.state;
        defer self.state = outer_state;
        self.state = null;
        return self.ofInitializer(.{ .node = init_node, .asks_for = .value });
    }

    fn ofInitializer(self: *Evaluator, question: Question) Error!Estimate {
        if (self.initializer_answers.get(question)) |answer| return answer;
        const answer = switch (question.asks_for) {
            .value => try self.valueOf(question.node),
            .length => try self.lengthOf(question.node),
        };
        try self.initializer_answers.put(self.engine.allocator, question, answer);
        return answer;
    }

    /// The number of elements of an array, a slice or a string.
    pub fn lengthOf(self: *Evaluator, node: u32) Error!Estimate {
        const tree = self.file.tree;
        const datas = tree.nodes.items(.data);
        var array_buffer: [2]Ast.Node.Index = undefined;
        if (tree.fullArrayInit(&array_buffer, @enumFromInt(node))) |array| return .constant(@intCast(array.ast.elements.len));

        var frame: OpenQuestions.Frame = undefined;
        if (!self.open.enter(&frame, .{ .node = node, .asks_for = .length })) return .{};
        defer self.open.leave(&frame);

        switch (tree.nodes.items(.tag)[node]) {
            .string_literal => {
                const text = tree.tokenSlice(tree.nodes.items(.main_token)[node]);
                // An escape sequence is longer than the byte that it stands for.
                if (std.mem.indexOfScalar(u8, text, '\\') != null) return .{};
                return .constant(@intCast(text.len -| 2));
            },
            .identifier, .field_access => {
                if (try self.lengthOfArrayType(node)) |length| return length;
                const from_state = self.lengthInState(node);
                if (from_state.isKnown()) return from_state;
                if (tree.nodes.items(.tag)[node] != .identifier) return .{};
                const decl = self.file.varDeclOf(node) orelse return .{};
                // A `var` that is not an array itself can point to another array by now.
                if (!self.file.isConst(decl) and !self.file.expr(node).isArrayValue()) return .{};
                const init_node = @intFromEnum(decl.ast.init_node.unwrap() orelse return .{});
                return self.ofInitializer(.{ .node = init_node, .asks_for = .length });
            },
            .grouped_expression, .unwrap_optional => return self.lengthOf(@intFromEnum(datas[node].node_and_token[0])),
            .@"try", .address_of, .deref => return self.lengthOf(@intFromEnum(datas[node].node)),
            .@"catch" => return self.lengthOf(@intFromEnum(datas[node].node_and_node[0])),
            .@"orelse" => {
                const optional, const other = datas[node].node_and_node;
                return self.lengthOf(@intFromEnum(if (isNull(tree, optional)) other else optional));
            },
            .builtin_call_two, .builtin_call_two_comma => {
                const name = type_exprs.builtinCallName(tree, node) orelse return .{};
                if (!std.mem.eql(u8, name, "@as")) return .{};
                var buffer: [2]Ast.Node.Index = undefined;
                const params = tree.builtinCallParams(&buffer, @enumFromInt(node)) orelse return .{};
                return if (params.len == 2) self.lengthOf(@intFromEnum(params[1])) else .{};
            },
            else => return .{},
        }
    }

    fn lengthOfArrayType(self: *Evaluator, node: u32) Error!?Estimate {
        const declared = (self.file.expr(node).declaredType() orelse return null).payloadType().pointeeOrSelf();
        const array = declared.file.tree.fullArrayType(@enumFromInt(declared.node)) orelse return null;
        const length = try self.engine.numbers.constantOf(declared.at(array.ast.elem_count)) orelse return null;
        return .constant(length);
    }

    fn lengthInState(self: *Evaluator, node: u32) Estimate {
        const state = self.state orelse return .{};
        const length_var = self.lengthVar(node) orelse return .{};
        const range = state.constraints.get().knownRange(length_var, state.env.get());
        return .{
            .range = range,
            .is_not_zero = !range.contains(0) or state.constraints.get().excludes(length_var, 0),
            .is_derived = !std.meta.eql(range, state.constraints.get().directRange(length_var, state.env.get())),
        };
    }

    /// The id of the variable `node.len`.
    fn lengthVar(self: *Evaluator, node: u32) ?ids.VarId {
        const resolution = AnalysisEngine.var_resolution;
        const base = resolution.resolveVarIdFromExpr(self.engine, node, self.cfg) orelse return null;
        return resolution.combineFieldAccessId(base, resolution.hashFieldName("len"));
    }

    /// How the index `index_node` relates to the length of `array_node`, from checks that compare
    /// the two. Null when no check does.
    pub fn relationToLength(self: *Evaluator, index_node: u32, array_node: u32) Error!?CompareOp {
        const state = self.state orelse return null;
        const length_var = self.lengthVar(array_node) orelse return null;
        const tree = self.file.tree;
        var node = index_node;
        while (tree.nodes.items(.tag)[node] == .grouped_expression) {
            node = @intFromEnum(tree.nodes.items(.data)[node].node_and_token[0]);
        }
        const variable = try AnalysisEngine.var_resolution.resolveConditionVar(self.engine, node, self.cfg) orelse return null;
        if (variable.sharing != .none) return null;
        return state.constraints.get().relation(variable.var_id, length_var);
    }

    /// True when `node` is in a branch of an `if` whose condition allows that `array_node` has
    /// exactly `length` elements, and no fewer: `if (s.len >= 16) { ... }` allows 16.
    pub fn isLengthAllowedByEnclosingIf(self: *Evaluator, parent_map: []const u32, node: u32, array_node: u32, length: i64) Error!bool {
        const length_var = self.lengthVar(array_node) orelse return false;
        const tree = self.file.tree;
        const wanted = constraints_mod.Constraint.intCompare(length_var, .ge, length);
        var child = node;
        while (parent_map[child] != 0) : (child = parent_map[child]) {
            const full_if = tree.fullIf(@enumFromInt(parent_map[child])) orelse continue;
            const condition = @intFromEnum(full_if.ast.cond_expr);
            if (condition == child or full_if.payload_token != null) continue;
            const truth = @intFromEnum(full_if.ast.then_expr) == child;
            for (try AnalysisEngine.branch_constraints.conditionCases(self.engine, condition, truth, self.cfg)) |facts| {
                for (facts) |fact| {
                    if (fact.eql(wanted)) return true;
                }
            }
        }
        return false;
    }

    /// Whether the element behind the last one can be read: `s[s.len]` is the sentinel of
    /// `s: [:0]const u8`. Null when the source does not show the type.
    pub fn hasSentinel(self: *Evaluator, array_node: u32) ?bool {
        const declared = (self.file.expr(array_node).declaredType() orelse return null).payloadType();
        const array_type = if (declared.shape() == .slice) declared else declared.pointeeOrSelf();
        const tree = array_type.file.tree;
        if (tree.fullPtrType(@enumFromInt(array_type.node))) |pointer| {
            return if (pointer.size == .slice) pointer.ast.sentinel != .none else null;
        }
        const array = tree.fullArrayType(@enumFromInt(array_type.node)) orelse return null;
        return array.ast.sentinel != .none;
    }
};

fn isNull(tree: *const Ast, node: Ast.Node.Index) bool {
    return tree.nodeTag(node) == .identifier and std.mem.eql(u8, tree.tokenSlice(tree.nodeMainToken(node)), "null");
}

/// The value of `payload orelse other`, when it is not known which of the two it is.
fn eitherOf(payload: Estimate, other: Estimate) Estimate {
    return .{
        .range = payload.range.hull(other.range),
        .is_attained = payload.is_attained and other.is_attained,
        .is_not_zero = payload.is_not_zero and other.is_not_zero,
        .is_computed = payload.is_computed or other.is_computed,
        .is_derived = payload.is_derived or other.is_derived,
        .is_combined = payload.is_combined or other.is_combined,
        .fallback = other.value(),
    };
}

fn negated(operand: Estimate) Estimate {
    return .{
        .range = .{
            .min = if (operand.range.max) |max| std.math.negate(max) catch null else null,
            .max = if (operand.range.min) |min| std.math.negate(min) catch null else null,
        },
        .is_attained = operand.is_attained,
        .is_not_zero = operand.is_not_zero,
        .is_computed = operand.is_computed,
        .is_derived = operand.is_derived,
        .is_combined = operand.is_combined,
    };
}

/// The value of `lhs <operator> rhs`. Where the code goes on, the operator did not overflow.
fn arithmetic(tag: Ast.Node.Tag, lhs: Estimate, rhs: Estimate) Estimate {
    const range: Range = switch (tag) {
        .add => .{
            .min = checked(std.math.add, lhs.range.min, rhs.range.min),
            .max = checked(std.math.add, lhs.range.max, rhs.range.max),
        },
        .sub => .{
            .min = checked(std.math.sub, lhs.range.min, rhs.range.max),
            .max = checked(std.math.sub, lhs.range.max, rhs.range.min),
        },
        .mul => product(lhs.range, rhs.range),
        .div, .mod => blk: {
            const dividend = lhs.value() orelse return .{};
            const divisor = rhs.value() orelse return .{};
            // Zig accepts `/` and `%` on runtime integers only when these are not negative.
            if (dividend < 0 or divisor <= 0) return .{};
            const result = if (tag == .div) @divTrunc(dividend, divisor) else @rem(dividend, divisor);
            break :blk .{ .min = result, .max = result };
        },
        else => unreachable, // the caller passes these operators only
    };
    return .{
        .range = range,
        .is_attained = lhs.is_attained and rhs.is_attained,
        .is_not_zero = !range.contains(0) or (tag == .mul and lhs.is_not_zero and rhs.is_not_zero),
        .is_computed = true,
        .is_derived = lhs.is_derived or rhs.is_derived,
        .is_combined = lhs.is_combined or rhs.is_combined or (lhs.value() == null and rhs.value() == null),
    };
}

fn checked(comptime operation: anytype, lhs: ?i64, rhs: ?i64) ?i64 {
    return operation(i64, lhs orelse return null, rhs orelse return null) catch null;
}

fn product(lhs: Range, rhs: Range) Range {
    var result: Range = .{};
    for ([_]?i64{ lhs.min, lhs.max }) |a| {
        for ([_]?i64{ rhs.min, rhs.max }) |b| {
            const corner = checked(std.math.mul, a, b) orelse return .{};
            result.min = if (result.min) |min| @min(min, corner) else corner;
            result.max = if (result.max) |max| @max(max, corner) else corner;
        }
    }
    return result;
}

test "arithmetic on ranges with open ends" {
    const testing = std.testing;
    const at_least_two: Estimate = .{ .range = .{ .min = 2 }, .is_not_zero = true };
    const up_to_nine: Estimate = .{ .range = .{ .max = 9 } };
    const one: Estimate = .constant(1);

    try testing.expectEqual(Range{ .min = 1 }, arithmetic(.sub, at_least_two, one).range);
    try testing.expectEqual(Range{ .max = 10 }, arithmetic(.add, up_to_nine, one).range);
    try testing.expectEqual(Range{}, arithmetic(.add, up_to_nine, at_least_two).range);
    try testing.expect(arithmetic(.sub, at_least_two, one).is_not_zero);
    try testing.expect(!arithmetic(.sub, at_least_two, .constant(2)).is_not_zero);
    try testing.expect(arithmetic(.mul, at_least_two, .constant(-3)).is_not_zero);
    try testing.expectEqual(Range{ .max = -2 }, negated(at_least_two).range);
    try testing.expectEqual(null, arithmetic(.add, .constant(std.math.maxInt(i64)), one).value());
    try testing.expectEqual(6, arithmetic(.mul, .constant(2), .constant(3)).value());
    try testing.expectEqual(2, arithmetic(.div, .constant(13), .constant(5)).value());
    try testing.expectEqual(null, arithmetic(.mod, .constant(13), .constant(0)).value());
    try testing.expect(!arithmetic(.add, up_to_nine, one).is_attained);
}
