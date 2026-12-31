//! Expressions that compile and are nearly always a typo: a condition that is constant because
//! of the way it is written, or a statement without an effect. Two expressions are equal when
//! their tokens are.

const std = @import("std");
const Rule = @import("../rule.zig").Rule;
const Source = @import("../source.zig").Source;
const Diagnostic = @import("../diagnostic.zig").Diagnostic;
const RuleError = @import("../rule.zig").RuleError;
const ast_walk = @import("../ast_walk.zig");
const type_exprs = @import("../analysis/type_exprs.zig");
const semantic_types = @import("../semantic/types.zig");
const bindings = @import("../bindings.zig");

const Ast = std.zig.Ast;
const Node = Ast.Node;

pub const SuspiciousExpressionRule = struct {
    pub const rule: Rule = .{
        .name = "suspicious-expression",
        .checkFn = check,
    };

    fn check(src: *Source, allocator: std.mem.Allocator, diagnostics: *std.ArrayList(Diagnostic)) RuleError!void {
        const tree = try src.ast();
        // A tree with errors has nodes with missing parts, and tokens that are not a part of any.
        if (tree.errors.len != 0) return;
        var context: Context = .{
            .src = src,
            .tree = tree,
            .file = try src.semantics(),
            .allocator = allocator,
            .diagnostics = diagnostics,
        };
        defer allocator.free(context.parent_map);
        for (context.tree.nodes.items(.tag), 0..) |tag, i| {
            const node: Node.Index = @enumFromInt(i);
            switch (tag) {
                .equal_equal,
                .bang_equal,
                .less_than,
                .greater_than,
                .less_or_equal,
                .greater_or_equal,
                => try context.checkComparison(node),
                .sub, .sub_wrap, .sub_sat, .div, .mod, .bit_xor => try context.checkOperands(node),
                .bool_and, .bool_or, .bit_and, .bit_or => try context.checkChain(node),
                .assign => try context.checkAssignment(node),
                .@"if", .if_simple => try context.checkIf(node),
                else => {},
            }
        }
    }
};

/// Chains with more operands than this are not compared.
const max_operands = 32;

const Context = struct {
    src: *Source,
    tree: *const Ast,
    file: *const semantic_types.File,
    allocator: std.mem.Allocator,
    diagnostics: *std.ArrayList(Diagnostic),
    /// Built for the first candidate; most files have none. Read it with `parents()`.
    parent_map: []u32 = &.{},

    fn checkComparison(self: *Context, node: Node.Index) RuleError!void {
        const left, const right = self.tree.nodeData(node).node_and_node;
        const tag = self.tree.nodeTag(node);
        if (self.sameExpression(left, right)) {
            // `x != x` is the test for NaN.
            const is_nan_test = tag == .equal_equal or tag == .bang_equal;
            return self.checkSameOperands(node, left, is_nan_test);
        }

        // `x >= 0`, `x < 0` and the mirrored `0 <= x`, `0 > x`.
        const value, const zero, const always = switch (tag) {
            .greater_or_equal => .{ left, right, true },
            .less_than => .{ left, right, false },
            .less_or_equal => .{ right, left, true },
            .greater_than => .{ right, left, false },
            else => return,
        };
        if (numberValue(self.tree, zero) != 0) return;
        if (!self.isUnsigned(value)) return;
        // `assert(x >= 0)` states the range of a value for the reader.
        if (always and try self.isAsserted(node)) return;
        return self.report(node, "comparison is always {}: the value is unsigned", .{always});
    }

    fn checkOperands(self: *Context, node: Node.Index) RuleError!void {
        const left, const right = self.tree.nodeData(node).node_and_node;
        if (!self.sameExpression(left, right)) return;
        // For an infinite `x`, `x - x` and `x / x` are NaN, and numeric code uses this.
        const gives_nan = switch (self.tree.nodeTag(node)) {
            .sub, .div, .mod => true,
            else => false,
        };
        return self.checkSameOperands(node, left, gives_nan);
    }

    fn checkSameOperands(self: *Context, node: Node.Index, operand: Node.Index, meaningful_for_float: bool) RuleError!void {
        if (isNumber(self.tree, operand)) return;
        if (meaningful_for_float and !self.cannotBeFloat(operand)) return;
        if (!self.isRepeatable(operand)) return;
        return self.report(node, "both operands of '{s}' are the same expression", .{self.operator(node)});
    }

    /// `a and b and a`, `x != 1 or x != 2`. The tree of a chain leans to the left, so each
    /// operand is compared with the ones before it at the node that adds it.
    fn checkChain(self: *Context, node: Node.Index) RuleError!void {
        const tag = self.tree.nodeTag(node);
        const left, const right = self.tree.nodeData(node).node_and_node;
        var buffer: [max_operands]Node.Index = undefined;
        var operands: std.ArrayList(Node.Index) = .initBuffer(&buffer);
        if (!self.collectOperands(left, tag, &operands)) return;
        const earlier = operands.items.len;
        if (!self.collectOperands(right, tag, &operands)) return;

        for (operands.items[earlier..], earlier..) |operand, index| {
            for (operands.items[0..earlier], 0..) |previous, previous_index| {
                const finding: Finding = if (self.sameExpression(previous, operand) and !isNumber(self.tree, operand))
                    .repeated
                else if (self.excludesEachOther(tag, previous, operand))
                    .constant
                else
                    continue;
                for (operands.items[previous_index .. index + 1]) |between| {
                    if (!self.isRepeatable(between)) return;
                }
                return switch (finding) {
                    .repeated => self.report(operand, "operand of '{s}' repeats an earlier operand", .{self.operator(node)}),
                    .constant => self.report(node, "condition is always {}: it compares the same value with two different constants", .{tag == .bool_or}),
                };
            }
        }
    }

    const Finding = enum { repeated, constant };

    fn collectOperands(self: *Context, node: Node.Index, tag: Node.Tag, operands: *std.ArrayList(Node.Index)) bool {
        const operand = self.withoutParentheses(node);
        if (self.tree.nodeTag(operand) == tag) {
            const left, const right = self.tree.nodeData(operand).node_and_node;
            return self.collectOperands(left, tag, operands) and self.collectOperands(right, tag, operands);
        }
        if (operands.items.len == operands.capacity) return false;
        operands.appendAssumeCapacity(operand);
        return true;
    }

    /// `x != A` and `x != B` in an `or`, or `x == A` and `x == B` in an `and`.
    fn excludesEachOther(self: *Context, chain: Node.Tag, first: Node.Index, second: Node.Index) bool {
        const comparison: Node.Tag = switch (chain) {
            .bool_or => .bang_equal,
            .bool_and => .equal_equal,
            else => return false,
        };
        if (self.tree.nodeTag(first) != comparison or self.tree.nodeTag(second) != comparison) return false;
        const a = self.tree.nodeData(first).node_and_node;
        const b = self.tree.nodeData(second).node_and_node;
        inline for (.{ .{ a[0], a[1] }, .{ a[1], a[0] } }) |x| {
            inline for (.{ .{ b[0], b[1] }, .{ b[1], b[0] } }) |y| {
                if (self.areDifferentConstants(x[1], y[1]) and self.sameExpression(x[0], y[0])) return true;
            }
        }
        return false;
    }

    fn checkAssignment(self: *Context, node: Node.Index) RuleError!void {
        const target, const value = self.tree.nodeData(node).node_and_node;
        if (!self.sameExpression(target, value) or !self.isRepeatable(target)) return;
        return self.report(node, "assignment of a value to itself has no effect", .{});
    }

    fn checkIf(self: *Context, node: Node.Index) RuleError!void {
        const full = self.tree.fullIf(node) orelse return;
        const else_expr = full.ast.else_expr.unwrap() orelse return;
        // The branches of an `if` with a capture can have equal tokens and different types.
        if (full.payload_token == null and full.error_token == null and
            self.sameExpression(full.ast.then_expr, else_expr) and !self.isEmptyBlock(else_expr) and
            !self.hasComment(full.ast.then_expr, else_expr))
        {
            try self.report(full.ast.cond_expr, "both branches of this 'if' are the same", .{});
        }
        try self.checkRepeatedCondition(full, else_expr);
    }

    /// Compares the condition of each `if` with the ones that follow it in the chain.
    fn checkRepeatedCondition(self: *Context, first: Ast.full.If, first_else: Node.Index) RuleError!void {
        if (!self.isRepeatable(first.ast.cond_expr)) return;
        var next = first_else;
        while (self.tree.fullIf(next)) |full| {
            if (!self.isRepeatable(full.ast.cond_expr)) return;
            if (self.sameExpression(first.ast.cond_expr, full.ast.cond_expr)) {
                return self.report(full.ast.cond_expr, "condition repeats an earlier one of this 'if' chain, so the branch never runs", .{});
            }
            next = full.ast.else_expr.unwrap() orelse return;
        }
    }

    /// A comment before or in the branches `first` to `last`, or after them on the same line.
    fn hasComment(self: *Context, first: Node.Index, last: Node.Index) bool {
        const last_token = self.tree.lastToken(last);
        // The token before the first branch closes the condition.
        var token = self.tree.firstToken(first) - 1;
        while (token + 1 < self.tree.tokens.len) : (token += 1) {
            const gap_start = self.tree.tokenStart(token) + self.tree.tokenSlice(token).len;
            const gap = self.tree.source[gap_start..self.tree.tokenStart(token + 1)];
            const line_end = std.mem.indexOfScalar(u8, gap, '\n');
            const relevant = if (token >= last_token) gap[0 .. line_end orelse gap.len] else gap;
            if (std.mem.indexOf(u8, relevant, "//") != null) return true;
            if (token >= last_token and line_end != null) return false;
        }
        return false;
    }

    /// Whether the expression is, alone or as an operand of `and`, the argument of a function
    /// named `assert`.
    fn isAsserted(self: *Context, node: Node.Index) RuleError!bool {
        const map = try self.parents();
        var parent = map[@intFromEnum(node)];
        while (parent != 0) : (parent = map[parent]) {
            const parent_node: Node.Index = @enumFromInt(parent);
            switch (self.tree.nodeTag(parent_node)) {
                .bool_and, .grouped_expression => {},
                .call, .call_comma, .call_one, .call_one_comma => {
                    var buffer: [1]Node.Index = undefined;
                    const call = self.tree.fullCall(&buffer, parent_node) orelse return false;
                    return std.mem.eql(u8, self.tree.tokenSlice(self.tree.lastToken(call.ast.fn_expr)), "assert");
                },
                else => return false,
            }
        }
        return false;
    }

    fn parents(self: *Context) RuleError![]const u32 {
        if (self.parent_map.len == 0) self.parent_map = try ast_walk.buildParentMap(self.allocator, self.tree);
        return self.parent_map;
    }

    fn report(self: *Context, node: Node.Index, comptime format: []const u8, args: anytype) RuleError!void {
        if (ast_walk.isInsideTypeOfOperand(self.tree, @intFromEnum(node), try self.parents())) return;

        const message = try std.fmt.allocPrint(self.allocator, format, args);
        defer self.allocator.free(message);
        const first = self.tree.firstToken(node);
        const last = self.tree.lastToken(node);
        const end = self.tree.tokenStart(last) + self.tree.tokenSlice(last).len;
        const range = try self.src.byteRangeToSourceRange(self.tree.tokenStart(first), end);
        const diagnostic = try Diagnostic.init(self.allocator, self.src.getFilePath(), SuspiciousExpressionRule.rule.name, .warning, message, range);
        try self.diagnostics.append(self.allocator, diagnostic);
    }

    fn operator(self: *Context, node: Node.Index) []const u8 {
        return self.tree.tokenSlice(self.tree.nodeMainToken(node));
    }

    fn withoutParentheses(self: *Context, node: Node.Index) Node.Index {
        var current = node;
        while (self.tree.nodeTag(current) == .grouped_expression) current = self.tree.nodeData(current).node_and_token[0];
        return current;
    }

    fn sameExpression(self: *Context, a: Node.Index, b: Node.Index) bool {
        const left = self.withoutParentheses(a);
        const right = self.withoutParentheses(b);
        const first = self.tree.firstToken(left);
        const count = self.tree.lastToken(left) - first;
        const other = self.tree.firstToken(right);
        if (self.tree.lastToken(right) - other != count) return false;
        for (0..count + 1) |i| {
            const offset: u32 = @intCast(i);
            if (self.tree.tokenTag(first + offset) != self.tree.tokenTag(other + offset)) return false;
            if (!std.mem.eql(u8, self.tree.tokenSlice(first + offset), self.tree.tokenSlice(other + offset))) return false;
        }
        return true;
    }

    fn isEmptyBlock(self: *Context, node: Node.Index) bool {
        var buffer: [2]Node.Index = undefined;
        const statements = self.tree.blockStatements(&buffer, node) orelse return false;
        return statements.len == 0;
    }

    /// Number, character, enum and error literals. A named constant is not judged: two names can
    /// have the same value.
    fn areDifferentConstants(self: *Context, a: Node.Index, b: Node.Index) bool {
        const left = self.withoutParentheses(a);
        const right = self.withoutParentheses(b);
        if (numberValue(self.tree, left)) |x| {
            const y = numberValue(self.tree, right) orelse return false;
            return x != y;
        }
        const tag = self.tree.nodeTag(left);
        if (tag != self.tree.nodeTag(right)) return false;
        return switch (tag) {
            .enum_literal, .error_value => !std.mem.eql(
                u8,
                bindings.normalizeName(self.tree.tokenSlice(self.tree.lastToken(left))),
                bindings.normalizeName(self.tree.tokenSlice(self.tree.lastToken(right))),
            ),
            else => false,
        };
    }

    fn cannotBeFloat(self: *Context, node: Node.Index) bool {
        const expr = self.file.expr(@intFromEnum(self.withoutParentheses(node)));
        if (expr.isLengthOfSequence()) return true;
        const declared = expr.declaredType() orelse return false;
        return declared.cannotBeFloat();
    }

    fn isUnsigned(self: *Context, node: Node.Index) bool {
        const expr = self.file.expr(@intFromEnum(self.withoutParentheses(node)));
        if (expr.isLengthOfSequence()) return true;
        const name = (expr.declaredType() orelse return false).primitiveTypeName() orelse return false;
        return name[0] == 'u' or std.mem.startsWith(u8, name, "c_u");
    }

    /// Whether a second evaluation gives the same value: the expression has no side effect and
    /// reads no `volatile` memory.
    fn isRepeatable(self: *Context, node: Node.Index) bool {
        var visitor: Repeatable = .{ .file = self.file };
        ast_walk.walk(Repeatable, self.tree, @intFromEnum(node), &visitor) catch |err| switch (err) {};
        return !visitor.stop;
    }
};

const Repeatable = struct {
    file: *const semantic_types.File,
    /// Set by the first part that cannot be repeated, which ends the walk.
    stop: bool = false,

    pub fn visit(self: *Repeatable, tree: *const Ast, node: u32, tag: Node.Tag) error{}!void {
        self.stop = switch (tag) {
            .identifier,
            .number_literal,
            .char_literal,
            .string_literal,
            .multiline_string_literal,
            .enum_literal,
            .error_value,
            .grouped_expression,
            .unwrap_optional,
            .address_of,
            .negation,
            .negation_wrap,
            .bit_not,
            .bool_not,
            .add,
            .add_wrap,
            .add_sat,
            .sub,
            .sub_wrap,
            .sub_sat,
            .mul,
            .mul_wrap,
            .mul_sat,
            .div,
            .mod,
            .shl,
            .shl_sat,
            .shr,
            .bit_and,
            .bit_or,
            .bit_xor,
            .bool_and,
            .bool_or,
            .equal_equal,
            .bang_equal,
            .less_than,
            .greater_than,
            .less_or_equal,
            .greater_or_equal,
            .@"orelse",
            => false,
            .deref => self.isVolatile(@intFromEnum(tree.nodeData(@enumFromInt(node)).node)),
            .field_access => self.isVolatile(@intFromEnum(tree.nodeData(@enumFromInt(node)).node_and_token[0])),
            .array_access => self.isVolatile(@intFromEnum(tree.nodeData(@enumFromInt(node)).node_and_node[0])),
            .slice, .slice_open, .slice_sentinel => false,
            .builtin_call, .builtin_call_comma, .builtin_call_two, .builtin_call_two_comma => self.hasEffect(tree, node),
            else => true,
        };
    }

    fn hasEffect(self: *Repeatable, tree: *const Ast, builtin: u32) bool {
        const name = type_exprs.builtinCallName(tree, builtin) orelse return true;
        if (!std.mem.eql(u8, name, "@field")) return !isPureBuiltin(name);
        var buffer: [2]Node.Index = undefined;
        const params = tree.builtinCallParams(&buffer, @enumFromInt(builtin)) orelse return true;
        return params.len == 0 or self.isVolatile(@intFromEnum(params[0]));
    }

    fn isVolatile(self: *Repeatable, base: u32) bool {
        const declared = self.file.expr(base).declaredType() orelse return false;
        return declared.isVolatilePointer();
    }
};

/// Casts and arithmetic. Any other builtin counts as one with an effect.
fn isPureBuiltin(name: []const u8) bool {
    const names = [_][]const u8{
        "@as",        "@intCast", "@floatCast",    "@truncate",     "@bitCast",     "@ptrCast",  "@alignCast",
        "@constCast", "@min",     "@max",          "@abs",          "@intFromBool", "@divTrunc", "@divFloor",
        "@divExact",  "@mod",     "@rem",          "@intFromEnum",  "@enumFromInt", "@sizeOf",   "@bitSizeOf",
        "@alignOf",   "@tagName", "@floatFromInt", "@intFromFloat", "@intFromPtr",  "@popCount", "@clz",
        "@ctz",
    };
    for (names) |pure| {
        if (std.mem.eql(u8, name, pure)) return true;
    }
    return false;
}

fn isNumber(tree: *const Ast, node: Node.Index) bool {
    return numberValue(tree, node) != null or tree.nodeTag(node) == .number_literal;
}

/// The value of an integer or character literal, also of a negative one. Null for a float and for
/// a number above u64.
fn numberValue(tree: *const Ast, node: Node.Index) ?i128 {
    const text = tree.tokenSlice(tree.nodeMainToken(node));
    switch (tree.nodeTag(node)) {
        .number_literal => return switch (std.zig.parseNumberLiteral(text)) {
            .int => |value| value,
            .big_int, .float, .failure => null,
        },
        .char_literal => return switch (std.zig.parseCharLiteral(text)) {
            .success => |value| value,
            .failure => null,
        },
        .negation => return -(numberValue(tree, tree.nodeData(node).node) orelse return null),
        else => return null,
    }
}

test "a file that does not parse gives no report and no crash" {
    const allocator = std.testing.allocator;
    const sources = [_][:0]const u8{
        "const x = T == fn ();",
        "const x = a | b | fn (u32);",
        "fn f() void { if (a and b and fn ()) {} }",
        "fn f(x: u32) bool { return x >= 0 and ; }",
    };
    for (sources) |code| {
        var source = Source.init(allocator, "test.zig", code);
        defer source.deinit();
        var diagnostics: std.ArrayList(Diagnostic) = .empty;
        defer diagnostics.deinit(allocator);
        try SuspiciousExpressionRule.rule.check(&source, allocator, &diagnostics);
        try std.testing.expectEqual(0, diagnostics.items.len);
    }
}
