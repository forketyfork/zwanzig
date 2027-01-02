const std = @import("std");
const assertions = @import("../../assertions.zig");
const ast_walk = @import("../../ast_walk.zig");
const call_utils = @import("../../analysis/call_utils.zig");
const ids = @import("../../ids.zig");
const Cfg = @import("../../cfg.zig").Cfg;
const CfgNode = @import("../../cfg.zig").CfgNode;
const Source = @import("../../source.zig").Source;
const Constraint = @import("../constraints.zig").Constraint;
const CompareOp = @import("../constraints.zig").CompareOp;
const Change = @import("../../semantic/unseen_writes.zig").Change;

const Error = std.mem.Allocator.Error;

/// Constraints that hold together.
pub const Facts = []const Constraint;

/// The ways in which a condition gets a value. `a != null and b != null` is false when `a` is
/// null, or when `a` is not null and `b` is null: two cases, each with its own facts. A case
/// without facts stands alone, because it covers every other one.
pub const Cases = []const Facts;

pub const no_facts: Cases = &.{&.{}};

/// More cases than this become one case without facts. Each case is a state of its own.
const max_cases = 8;

/// The way that the evaluation of a statement takes to one of its operands.
pub const OperandPath = struct {
    /// From the statement to the operand.
    steps: []const Step,

    pub const Step = struct {
        /// The operands that run first and can change a variable.
        evaluated_before: []const u32,
        /// What holds after them when the evaluation goes on to the operand.
        cases: Cases,
    };
};

/// What the cases of a node depend on: nothing but the syntax tree.
pub const CaseKey = struct {
    node: u32,
    truth: bool,
    question: enum { branch, condition, assertion, prong, for_body },
};

pub fn mixin(comptime _Engine: type) type {
    return struct {
        /// The cases of a branch node on its edge for `truth`: `branch_true` when true,
        /// `branch_false` when false.
        pub fn branchCases(self: *_Engine, branch: *const CfgNode, truth: bool, current_cfg: *const Cfg) Error!Cases {
            const ir_node = branch.ir_node;
            const operand = ir_node.operand_node orelse return no_facts;

            if (ir_node.operand2_node) |compared_value| {
                return singleFact(self, Constraint.intCompare(ids.nodeVarId(operand), .eq, compared_value), truth);
            }

            const src = self.source orelse return no_facts;
            const tree = try src.ast();
            const statement = ir_node.ast_node orelse return no_facts;
            const key: CaseKey = .{ .node = statement, .truth = truth, .question = .branch };
            if (self.condition_cases.get(key)) |known| return known;
            const cases = switch (operandTest(tree, statement)) {
                .boolean => try conditionCases(self, operand, truth, current_cfg),
                .payload => try payloadCases(self, operand, truth, current_cfg),
                .other => no_facts,
            };
            try self.condition_cases.put(key, cases);
            return cases;
        }

        /// The cases of the condition of a `while` on the edge into the body, when `truth` is true,
        /// and on the edge that leaves the loop.
        pub fn loopCases(self: *_Engine, header: *const CfgNode, condition: u32, truth: bool, current_cfg: *const Cfg) Error!Cases {
            const src = self.source orelse return no_facts;
            const tree = try src.ast();
            const statement = header.ir_node.ast_node orelse return no_facts;
            const key: CaseKey = .{ .node = statement, .truth = truth, .question = .branch };
            if (self.condition_cases.get(key)) |known| return known;
            const cases = switch (operandTest(tree, statement)) {
                .boolean => try conditionCases(self, condition, truth, current_cfg),
                .payload => try payloadCases(self, condition, truth, current_cfg),
                .other => no_facts,
            };
            try self.condition_cases.put(key, cases);
            return cases;
        }

        /// What holds in the body of a `for`: it runs only when each range, such as `0..count`, is
        /// not empty. The ranges are evaluated once, before the loop, so a variable that the body
        /// changes gives no fact.
        pub fn forBodyCases(self: *_Engine, header: *const CfgNode, current_cfg: *const Cfg) Error!Cases {
            const for_node = header.ir_node.ast_node orelse return no_facts;
            const src = self.source orelse return no_facts;
            const tree = try src.ast();
            const key: CaseKey = .{ .node = for_node, .truth = true, .question = .for_body };
            if (self.condition_cases.get(key)) |known| return known;
            const full_for = tree.fullFor(@enumFromInt(for_node)) orelse return no_facts;

            const arena = self.condition_arena.allocator();
            var facts: std.ArrayList(Constraint) = .empty;
            for (full_for.ast.inputs) |input| {
                if (tree.nodeTag(input) != .for_range) continue;
                const start, const end = tree.nodeData(input).node_and_opt_node;
                try addComparison(self, arena, &facts, @intFromEnum(start), .lt, @intFromEnum(end.unwrap() orelse continue), current_cfg);
            }
            if (try _Engine.rounds.countedLoop(self, current_cfg, header.index)) |_| {
                try _Engine.rounds.appendFacts(self, arena, &facts, for_node, .lt, current_cfg);
            }
            const at_start = if (facts.items.len == 0) no_facts else try arena.dupe(Facts, &.{facts.items});
            const cases = try afterEvaluating(self, at_start, @intFromEnum(full_for.ast.then_expr), current_cfg);
            try self.condition_cases.put(key, cases);
            return cases;
        }

        /// What holds behind a `for` that ends without a `break`.
        pub fn forExitCases(self: *_Engine, header: *const CfgNode, current_cfg: *const Cfg) Error!Cases {
            const for_node = (try _Engine.rounds.countedLoop(self, current_cfg, header.index)) orelse return no_facts;
            const key: CaseKey = .{ .node = for_node, .truth = false, .question = .for_body };
            if (self.condition_cases.get(key)) |known| return known;
            const src = self.source orelse return no_facts;
            const tree = try src.ast();
            const full_for = tree.fullFor(@enumFromInt(for_node)) orelse return no_facts;
            const arena = self.condition_arena.allocator();
            var facts: std.ArrayList(Constraint) = .empty;
            try _Engine.rounds.appendFacts(self, arena, &facts, for_node, .eq, current_cfg);
            const at_end = if (facts.items.len == 0) no_facts else try arena.dupe(Facts, &.{facts.items});
            const cases = try afterEvaluating(self, at_end, @intFromEnum(full_for.ast.then_expr), current_cfg);
            try self.condition_cases.put(key, cases);
            return cases;
        }

        /// What a branch node of a `switch` says on the edge into the prong `case_node`.
        pub fn prongCases(self: *_Engine, branch: *const CfgNode, case_node: u32, current_cfg: *const Cfg) Error!Cases {
            // After `continue :label value`, the prong is chosen by another value.
            const operand = branch.ir_node.operand_node orelse return no_facts;
            const switch_node = branch.ir_node.ast_node orelse return no_facts;
            const src = self.source orelse return no_facts;
            const tree = try src.ast();

            const key: CaseKey = .{ .node = case_node, .truth = true, .question = .prong };
            if (self.condition_cases.get(key)) |known| return known;
            const arena = self.condition_arena.allocator();
            var facts: std.ArrayList(Constraint) = .empty;
            const case = tree.fullSwitchCase(@enumFromInt(case_node)) orelse unreachable;
            if (case.ast.values.len > 0) {
                try addProngValues(self, arena, &facts, operand, case.ast.values, current_cfg);
            } else {
                for (tree.switchFull(@enumFromInt(switch_node)).ast.cases) |other_node| {
                    const other = tree.fullSwitchCase(other_node) orelse unreachable;
                    for (other.ast.values) |value| try addExcludedValue(self, arena, &facts, operand, value, current_cfg);
                }
            }
            const cases = if (facts.items.len == 0) no_facts else try arena.dupe(Facts, &.{facts.items});
            try self.condition_cases.put(key, cases);
            return cases;
        }

        /// The operand is one of `values`: it is that value when there is one, and between the
        /// smallest and the largest one when all are numbers.
        fn addProngValues(
            self: *_Engine,
            arena: std.mem.Allocator,
            facts: *std.ArrayList(Constraint),
            operand: u32,
            values: []const std.zig.Ast.Node.Index,
            current_cfg: *const Cfg,
        ) Error!void {
            const src = self.source orelse return;
            const tree = try src.ast();
            const file = try src.semantics();
            var smallest: ?struct { node: u32, value: i64 } = null;
            var largest: @TypeOf(smallest) = null;
            for (values) |value| {
                const ends: [2]std.zig.Ast.Node.Index = if (tree.nodeTag(value) == .switch_range) tree.nodeData(value).node_and_node else .{ value, value };
                const first = try self.numbers.constantOf(file.expr(@intFromEnum(ends[0]))) orelse break;
                const last = try self.numbers.constantOf(file.expr(@intFromEnum(ends[1]))) orelse break;
                if (smallest == null or first < smallest.?.value) smallest = .{ .node = @intFromEnum(ends[0]), .value = first };
                if (largest == null or last > largest.?.value) largest = .{ .node = @intFromEnum(ends[1]), .value = last };
            } else {
                const low = smallest orelse return;
                const high = largest orelse return;
                if (low.value == high.value) return addComparison(self, arena, facts, operand, .eq, low.node, current_cfg);
                try addComparison(self, arena, facts, operand, .ge, low.node, current_cfg);
                try addComparison(self, arena, facts, operand, .le, high.node, current_cfg);
                return;
            }
            if (values.len == 1 and tree.nodeTag(values[0]) != .switch_range) {
                try addComparison(self, arena, facts, operand, .eq, @intFromEnum(values[0]), current_cfg);
            }
        }

        fn addExcludedValue(
            self: *_Engine,
            arena: std.mem.Allocator,
            facts: *std.ArrayList(Constraint),
            operand: u32,
            value: std.zig.Ast.Node.Index,
            current_cfg: *const Cfg,
        ) Error!void {
            const src = self.source orelse return;
            const tree = try src.ast();
            const file = try src.semantics();
            if (tree.nodeTag(value) != .switch_range) {
                return addComparison(self, arena, facts, operand, .ne, @intFromEnum(value), current_cfg);
            }
            // A range that starts at the smallest value leaves the numbers above it.
            const first, const last = tree.nodeData(value).node_and_node;
            const starts_at_zero = try self.numbers.constantOf(file.expr(@intFromEnum(first))) == 0;
            if (starts_at_zero and try self.numbers.kindOf(file.expr(operand)) == .unsigned_int) {
                try addComparison(self, arena, facts, operand, .gt, @intFromEnum(last), current_cfg);
            }
        }

        fn addComparison(
            self: *_Engine,
            arena: std.mem.Allocator,
            facts: *std.ArrayList(Constraint),
            lhs: u32,
            op: CompareOp,
            rhs: u32,
            current_cfg: *const Cfg,
        ) Error!void {
            if (try _Engine.comparisons.comparisonFact(self, lhs, op, rhs, current_cfg)) |fact| try facts.append(arena, fact);
        }

        const OperandTest = enum {
            /// The operand is true on the `branch_true` edge, and false on the `branch_false` edge.
            boolean,
            /// The operand has a payload on the `branch_true` edge: it is an optional that is not
            /// null, or an error union without an error.
            payload,
            /// The edges say nothing that the engine uses, as those of a `switch`.
            other,
        };

        fn operandTest(tree: *const std.zig.Ast, statement: u32) OperandTest {
            return switch (tree.nodes.items(.tag)[statement]) {
                .@"if", .if_simple => blk: {
                    const full_if = tree.fullIf(@enumFromInt(statement)) orelse unreachable;
                    break :blk if (full_if.payload_token != null) .payload else .boolean;
                },
                .@"while", .while_simple, .while_cont => blk: {
                    const full_while = tree.fullWhile(@enumFromInt(statement)) orelse unreachable;
                    break :blk if (full_while.payload_token != null) .payload else .boolean;
                },
                .@"orelse" => .payload,
                .bool_and, .bool_or => .boolean,
                else => .other,
            };
        }

        fn payloadCases(self: *_Engine, operand: u32, has_payload: bool, current_cfg: *const Cfg) Error!Cases {
            const src = self.source orelse return no_facts;
            const tree = try src.ast();
            switch (tree.nodes.items(.tag)[operand]) {
                .grouped_expression => {
                    return payloadCases(self, @intFromEnum(tree.nodes.items(.data)[operand].node_and_token[0]), has_payload, current_cfg);
                },
                // `a orelse b` has a payload when `a` has one, or when `b` does.
                .@"orelse" => {
                    const lhs, const rhs = tree.nodes.items(.data)[operand].node_and_node;
                    const both = try combined(
                        self,
                        try afterEvaluating(self, try payloadCases(self, @intFromEnum(lhs), false, current_cfg), @intFromEnum(rhs), current_cfg),
                        try payloadCases(self, @intFromEnum(rhs), has_payload, current_cfg),
                    );
                    if (!has_payload) return both;
                    return either(self, try payloadCases(self, @intFromEnum(lhs), true, current_cfg), both);
                },
                else => {},
            }
            const variable = try _Engine.var_resolution.resolveConditionVar(self, operand, current_cfg) orelse return no_facts;
            return singleFact(self, .{ .null_check = .{
                .var_id = variable.var_id,
                .is_null = false,
                .weak = variable.sharing != .none,
            } }, has_payload);
        }

        /// The cases in which a boolean expression evaluates to `truth`.
        pub fn conditionCases(self: *_Engine, cond_node: u32, truth: bool, current_cfg: *const Cfg) Error!Cases {
            const src = self.source orelse return no_facts;
            const tree = try src.ast();
            const tag = tree.nodes.items(.tag)[cond_node];
            const data = tree.nodes.items(.data)[cond_node];

            switch (tag) {
                .grouped_expression => return conditionCases(self, @intFromEnum(data.node_and_token[0]), truth, current_cfg),
                .bool_not => return conditionCases(self, @intFromEnum(data.node), !truth, current_cfg),
                .bool_and, .bool_or => {
                    const key: CaseKey = .{ .node = cond_node, .truth = truth, .question = .condition };
                    if (self.condition_cases.get(key)) |known| return known;
                    const cases = try operatorCases(self, tag, data.node_and_node, truth, current_cfg);
                    try self.condition_cases.put(key, cases);
                    return cases;
                },
                .equal_equal, .bang_equal, .less_than, .greater_than, .less_or_equal, .greater_or_equal => {
                    const lhs, const rhs = data.node_and_node;
                    const op = compareOp(tag);
                    const holds = if (truth) op else op.negate();
                    const fact = try _Engine.comparisons.comparisonFact(self, @intFromEnum(lhs), holds, @intFromEnum(rhs), current_cfg) orelse return no_facts;
                    return singleFact(self, fact, true);
                },
                else => {
                    if (_Engine.literals.evaluateLiteral(self, cond_node)) |literal| {
                        const value = literal.toBool() orelse return no_facts;
                        return if (value == truth) no_facts else singleFact(self, Constraint.literalBool(false), true);
                    }
                    const variable = try _Engine.var_resolution.resolveConditionVar(self, cond_node, current_cfg) orelse return no_facts;
                    if (variable.sharing == .others) return no_facts;
                    return singleFact(self, Constraint.boolCheck(variable.var_id, truth), true);
                },
            }
        }

        fn compareOp(tag: std.zig.Ast.Node.Tag) CompareOp {
            return switch (tag) {
                .equal_equal => .eq,
                .bang_equal => .ne,
                .less_than => .lt,
                .greater_than => .gt,
                .less_or_equal => .le,
                .greater_or_equal => .ge,
                else => unreachable, // the caller passes comparisons only
            };
        }

        fn operatorCases(
            self: *_Engine,
            tag: std.zig.Ast.Node.Tag,
            operands: struct { std.zig.Ast.Node.Index, std.zig.Ast.Node.Index },
            truth: bool,
            current_cfg: *const Cfg,
        ) Error!Cases {
            const lhs = @intFromEnum(operands[0]);
            const rhs = @intFromEnum(operands[1]);
            // The value of the left operand that ends the evaluation.
            const deciding = tag == .bool_or;
            const both = try combined(
                self,
                try afterEvaluating(self, try conditionCases(self, lhs, !deciding, current_cfg), rhs, current_cfg),
                try conditionCases(self, rhs, truth, current_cfg),
            );
            if (truth != deciding) return both;
            return either(self, try conditionCases(self, lhs, deciding, current_cfg), both);
        }

        /// What is left of the facts of `cases` when `node` is evaluated after them. A fact about a
        /// variable that `node` assigns goes. A variable that `node` can change in another way, for
        /// example in a call, keeps only that it was not null, as a guard that contradicts nothing.
        fn afterEvaluating(self: *_Engine, cases: Cases, node: u32, current_cfg: *const Cfg) Error!Cases {
            const effects = try self.effectsOf(node, .all, current_cfg) orelse return cases;
            if (effects.assigned.len == 0 and !effects.writes_pointee) return cases;
            try self.scanChangeableVars(current_cfg);

            const arena = self.condition_arena.allocator();
            const result = try arena.alloc(Facts, cases.len);
            for (cases, result) |facts, *kept_facts| {
                var kept: std.ArrayList(Constraint) = .empty;
                next_fact: for (facts) |fact| {
                    for (effects.assigned) |target| {
                        if (try isPartOfTarget(self, fact, target, current_cfg)) continue :next_fact;
                    }
                    var change: Change = .never;
                    for (fact.variables()) |variable| {
                        const of_variable = self.changeOf(effects, variable orelse continue, fact);
                        if (@intFromEnum(of_variable) > @intFromEnum(change)) change = of_variable;
                    }
                    const stays = change == .never or (change == .unknown and fact == .null_check) or
                        (change == .possible and fact.isAboutRounds());
                    if (stays) {
                        try kept.append(arena, fact);
                    } else if (fact == .null_check and !fact.null_check.is_null) {
                        var guard = fact;
                        guard.null_check.weak = true;
                        try kept.append(arena, guard);
                    }
                }
                if (kept.items.len == 0) return no_facts;
                kept_facts.* = kept.items;
            }
            return result;
        }

        /// True when the fact is about the assigned variable, or about a field of it.
        fn isPartOfTarget(self: *_Engine, fact: Constraint, target: u32, current_cfg: *const Cfg) Error!bool {
            const target_var = _Engine.var_resolution.resolveAssignedVarId(self, target, current_cfg) orelse return false;
            if (fact.mentions(target_var)) return true;
            const field_vars = try _Engine.var_resolution.fieldVarsOf(self, current_cfg) orelse return false;
            for (field_vars.of(target_var)) |field_var| {
                if (fact.mentions(field_var)) return true;
            }
            return false;
        }

        /// The cases in which a case of `first` and a case of `second` hold.
        fn combined(self: *_Engine, first: Cases, second: Cases) Error!Cases {
            // To leave facts out is right, only less precise.
            if (first.len * second.len > max_cases) return if (first.len <= second.len) first else second;
            const arena = self.condition_arena.allocator();
            const result = try arena.alloc(Facts, first.len * second.len);
            for (first, 0..) |first_facts, i| {
                for (second, 0..) |second_facts, j| {
                    result[i * second.len + j] = try std.mem.concat(arena, Constraint, &.{ first_facts, second_facts });
                }
            }
            return result;
        }

        /// The cases in which a case of `first` or a case of `second` holds.
        fn either(self: *_Engine, first: Cases, second: Cases) Error!Cases {
            if (first.len + second.len > max_cases) return no_facts;
            for ([_]Cases{ first, second }) |cases| {
                for (cases) |facts| {
                    if (facts.len == 0) return no_facts;
                }
            }
            return std.mem.concat(self.condition_arena.allocator(), Facts, &.{ first, second });
        }

        fn singleFact(self: *_Engine, holds_when_true: Constraint, truth: bool) Error!Cases {
            const arena = self.condition_arena.allocator();
            const facts = try arena.dupe(Constraint, &.{if (truth) holds_when_true else holds_when_true.negate()});
            return arena.dupe(Facts, &.{facts});
        }

        /// The cases of an assertion call that did not fail, such as `std.debug.assert(x != null)`
        /// or `testing.expectEqual(x, null)`, also with `try` in front. Null for any other node.
        pub fn assertionCases(self: *_Engine, node: u32, current_cfg: *const Cfg) Error!?Cases {
            const src = self.source orelse return null;
            const tree = try src.ast();
            const tags = tree.nodes.items(.tag);
            if (node >= tags.len) return null;

            const call_node = if (tags[node] == .@"try") @intFromEnum(tree.nodes.items(.data)[node].node) else node;
            if (!call_utils.isCallNode(tags[call_node])) return null;
            const key: CaseKey = .{ .node = call_node, .truth = true, .question = .assertion };
            if (self.condition_cases.get(key)) |known| return known;

            const cases = try findAssertionCases(self, src, tree, call_node, current_cfg) orelse return null;
            try self.condition_cases.put(key, cases);
            return cases;
        }

        fn findAssertionCases(
            self: *_Engine,
            src: *Source,
            tree: *const std.zig.Ast,
            call_node: u32,
            current_cfg: *const Cfg,
        ) Error!?Cases {
            var call_buf: [1]std.zig.Ast.Node.Index = undefined;
            const call = tree.fullCall(&call_buf, @enumFromInt(call_node)) orelse return null;
            const assertion = try assertions.resolve(src, call.ast.fn_expr, false) orelse return null;
            const args = call.ast.params;
            switch (assertion.kind() orelse return null) {
                .boolean => {
                    if (args.len == 0) return null;
                    return try conditionCases(self, @intFromEnum(args[0]), true, current_cfg);
                },
                .equality => {
                    if (args.len < 2) return null;
                    const lhs = @intFromEnum(args[0]);
                    const rhs = @intFromEnum(args[1]);
                    if (try _Engine.comparisons.comparisonFact(self, lhs, .eq, rhs, current_cfg)) |fact| return try singleFact(self, fact, true);

                    const lhs_is_value = _Engine.literals.isNonNullLiteral(self, lhs);
                    if (!lhs_is_value and !_Engine.literals.isNonNullLiteral(self, rhs)) return null;
                    return try payloadCases(self, if (lhs_is_value) rhs else lhs, true, current_cfg);
                },
            }
        }

        /// The way that the evaluation of `statement` takes to its operand `expr_node`.
        pub fn operandPath(
            self: *_Engine,
            expr_node: u32,
            statement: u32,
            parent_map: []const u32,
            current_cfg: *const Cfg,
        ) Error!OperandPath {
            const src = self.source orelse return .{ .steps = &.{} };
            const tree = try src.ast();

            const arena = self.condition_arena.allocator();
            var steps: std.ArrayList(OperandPath.Step) = .empty;
            var child = expr_node;
            while (child != statement) {
                const parent = parent_map[child];
                if (parent == 0) break;
                const evaluated_before = try operandsBefore(self, arena, tree, parent, child, current_cfg);
                const cases = try stepCases(self, tree, parent, child, current_cfg);
                if (evaluated_before.len > 0 or cases.len > 1 or cases[0].len > 0) {
                    try steps.append(arena, .{ .evaluated_before = evaluated_before, .cases = cases });
                }
                child = parent;
            }
            std.mem.reverse(OperandPath.Step, steps.items);
            return .{ .steps = steps.items };
        }

        /// What holds where the evaluation of `parent` gets to its operand `child`: the right side of
        /// `a orelse b` runs only when `a` is null, and the branches of an `if` expression depend on
        /// its condition.
        fn stepCases(self: *_Engine, tree: *const std.zig.Ast, parent: u32, child: u32, current_cfg: *const Cfg) Error!Cases {
            const datas = tree.nodes.items(.data);
            switch (tree.nodes.items(.tag)[parent]) {
                .bool_and, .bool_or => |tag| {
                    const lhs, const rhs = datas[parent].node_and_node;
                    if (@intFromEnum(rhs) != child) return no_facts;
                    return conditionCases(self, @intFromEnum(lhs), tag == .bool_and, current_cfg);
                },
                .@"orelse" => {
                    const lhs, const rhs = datas[parent].node_and_node;
                    if (@intFromEnum(rhs) != child) return no_facts;
                    return payloadCases(self, @intFromEnum(lhs), false, current_cfg);
                },
                .@"if", .if_simple => {
                    const full_if = tree.fullIf(@enumFromInt(parent)) orelse unreachable;
                    const condition = @intFromEnum(full_if.ast.cond_expr);
                    if (condition == child) return no_facts;
                    const truth = @intFromEnum(full_if.ast.then_expr) == child;
                    return switch (operandTest(tree, parent)) {
                        .payload => payloadCases(self, condition, truth, current_cfg),
                        .boolean => conditionCases(self, condition, truth, current_cfg),
                        .other => unreachable,
                    };
                },
                else => return no_facts,
            }
        }

        /// The operands of `parent` that run before `child` and can change a variable.
        fn operandsBefore(self: *_Engine, arena: std.mem.Allocator, tree: *const std.zig.Ast, parent: u32, child: u32, current_cfg: *const Cfg) Error![]const u32 {
            const Collector = struct {
                engine: *_Engine,
                cfg: *const Cfg,
                arena: std.mem.Allocator,
                end: std.zig.Ast.TokenIndex,
                found: std.ArrayList(u32) = .empty,

                fn visitChild(walked_tree: *const std.zig.Ast, node: u32, collector: *@This()) Error!void {
                    if (node == 0 or walked_tree.lastToken(@enumFromInt(node)) >= collector.end) return;
                    const effects = try collector.engine.effectsOf(node, .own, collector.cfg) orelse return;
                    if (effects.assigned.len > 0 or effects.writes_pointee) try collector.found.append(collector.arena, node);
                }
            };
            // The target of an assignment is not evaluated before its value.
            if (tree.nodes.items(.tag)[parent] == .assign) return &.{};
            var collector: Collector = .{ .engine = self, .cfg = current_cfg, .arena = arena, .end = tree.firstToken(@enumFromInt(child)) };
            try ast_walk.walkChildren(Collector, tree, parent, &collector, Collector.visitChild);
            return collector.found.items;
        }
    };
}
