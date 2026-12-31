//! What kind of number an expression holds, and the value of a constant, read from the
//! declarations of the source.

const std = @import("std");
const type_exprs = @import("../analysis/type_exprs.zig");
const ResolutionStack = @import("../resolution_stack.zig").ResolutionStack;
const types = @import("types.zig");

const Ast = std.zig.Ast;
const Expr = types.Expr;

pub const Kind = enum {
    unsigned_int,
    signed_int,
    /// An integer, but the source does not show its sign.
    int,
    float,
    /// The declared type is not a number.
    other,
    /// The source does not show the type.
    unknown,

    pub fn isInt(self: Kind) bool {
        return switch (self) {
            .unsigned_int, .signed_int, .int => true,
            .float, .other, .unknown => false,
        };
    }
};

/// Answers the two questions about expressions, and keeps the answers: without them, a constant
/// that names the one before it twice would double the work at each step.
pub const Numbers = struct {
    allocator: std.mem.Allocator,
    open: OpenQuestions = .{},
    kinds: std.AutoHashMapUnmanaged(Question, Kind) = .empty,
    constants: std.AutoHashMapUnmanaged(Question, ?i64) = .empty,

    const Question = struct { file: *const types.File, node: u32 };
    const OpenQuestions = ResolutionStack(Question, 128);
    const Error = std.mem.Allocator.Error;

    pub fn init(allocator: std.mem.Allocator) Numbers {
        return .{ .allocator = allocator };
    }

    pub fn deinit(self: *Numbers) void {
        self.kinds.deinit(self.allocator);
        self.constants.deinit(self.allocator);
    }

    /// The kind of number that the expression holds. An optional or an error union counts as its
    /// payload.
    pub fn kindOf(self: *Numbers, expr: Expr) Error!Kind {
        const question: Question = .{ .file = expr.file, .node = expr.node };
        if (self.kinds.get(question)) |known| return known;
        var frame: OpenQuestions.Frame = undefined;
        if (!self.open.enter(&frame, question)) return .unknown;
        defer self.open.leave(&frame);
        const kind = try self.findKind(expr);
        try self.kinds.put(self.allocator, question, kind);
        return kind;
    }

    fn findKind(self: *Numbers, expr: Expr) Error!Kind {
        const tree = expr.file.tree;
        switch (expr.tag()) {
            .number_literal => return switch (std.zig.parseNumberLiteral(tree.tokenSlice(tree.nodeMainToken(@enumFromInt(expr.node))))) {
                .int, .big_int => .int,
                .float => .float,
                .failure => .unknown,
            },
            .char_literal => return .int,
            .grouped_expression => return self.kindOf(expr.at(expr.data().node_and_token[0])),
            .negation, .negation_wrap, .bit_not => return self.kindOf(expr.at(expr.data().node)),
            .add, .add_wrap, .add_sat, .sub, .sub_wrap, .sub_sat, .mul, .mul_wrap, .mul_sat, .div, .mod, .bit_and, .bit_or, .bit_xor => {
                const lhs, const rhs = expr.data().node_and_node;
                return self.kindOfPeers(expr.at(lhs), expr.at(rhs));
            },
            .shl, .shl_sat, .shr => return self.kindOf(expr.at(expr.data().node_and_node[0])),
            .builtin_call, .builtin_call_comma, .builtin_call_two, .builtin_call_two_comma => return self.kindOfBuiltin(expr),
            .field_access => if (isLength(expr)) return .unsigned_int,
            .identifier => if (try self.kindOfDeclaration(expr)) |kind| return kind,
            else => {},
        }
        return kindOfType((expr.declaredType() orelse return .unknown).payloadType());
    }

    /// The kind of a variable that is declared without a type, and of the counter of a `for`. Null
    /// when the declared type tells it.
    fn kindOfDeclaration(self: *Numbers, identifier: Expr) Error!?Kind {
        const file = identifier.file;
        if (file.varDeclOf(identifier.node)) |decl| {
            if (decl.ast.type_node != .none) return null;
            return try self.kindOf(identifier.at(decl.ast.init_node.unwrap() orelse return null));
        }
        const decl = file.declOf(identifier.node) orelse return null;
        if (decl.kind != .capture) return null;
        const full_for = file.tree.fullFor(@enumFromInt(decl.node)) orelse return null;
        const input = forInputOf(file.tree, full_for, decl.name_token) orelse return null;
        return if (file.tree.nodeTag(input) == .for_range) .unsigned_int else null;
    }

    fn kindOfBuiltin(self: *Numbers, expr: Expr) Error!Kind {
        const tree = expr.file.tree;
        const name = type_exprs.builtinCallName(tree, expr.node) orelse return .unknown;
        var buffer: [2]Ast.Node.Index = undefined;
        const params = tree.builtinCallParams(&buffer, @enumFromInt(expr.node)) orelse return .unknown;
        if (std.mem.eql(u8, name, "@as")) {
            return if (params.len == 2) kindOfType(expr.at(params[0]).payloadType()) else .unknown;
        }
        for ([_][]const u8{ "@intCast", "@intFromFloat", "@intFromEnum" }) |to_int| {
            if (std.mem.eql(u8, name, to_int)) return .int;
        }
        for ([_][]const u8{ "@sizeOf", "@alignOf", "@bitSizeOf", "@intFromPtr", "@intFromBool", "@clz", "@ctz", "@popCount" }) |to_unsigned| {
            if (std.mem.eql(u8, name, to_unsigned)) return .unsigned_int;
        }
        for ([_][]const u8{ "@min", "@max", "@mod", "@rem", "@divTrunc", "@divFloor", "@divExact", "@addWithOverflow" }) |same_type| {
            if (!std.mem.eql(u8, name, same_type) or params.len == 0) continue;
            if (params.len == 2) return self.kindOfPeers(expr.at(params[0]), expr.at(params[1]));
            const kind = try self.kindOf(expr.at(params[0]));
            for (params[1..]) |param| if (try self.kindOf(expr.at(param)) != kind) return .unknown;
            return kind;
        }
        return .unknown;
    }

    /// The kind of `lhs + rhs`. An integer constant without a type takes the type of the other
    /// operand, which can be a float, and `u8` and `i32` give `i32`.
    fn kindOfPeers(self: *Numbers, lhs: Expr, rhs: Expr) Error!Kind {
        const lhs_kind = try self.kindOf(lhs);
        const rhs_kind = try self.kindOf(rhs);
        if (lhs_kind == rhs_kind) return lhs_kind;
        if (lhs_kind == .float or rhs_kind == .float) return .float;
        if (lhs_kind == .int and try self.constantOf(lhs) != null) return rhs_kind;
        if (rhs_kind == .int and try self.constantOf(rhs) != null) return lhs_kind;
        if (lhs_kind.isInt() and rhs_kind.isInt()) return .int;
        return switch (if (lhs_kind.isInt()) lhs_kind else rhs_kind) {
            .unsigned_int => .int,
            .signed_int => .signed_int,
            // It can be a constant that `constantOf` does not know, such as `10 / 2`.
            .int => .unknown,
            .float, .other, .unknown => .unknown,
        };
    }

    /// The value of an integer expression that is made of literals and of constants of containers.
    /// Null for a local constant: the engine knows its value on each path.
    pub fn constantOf(self: *Numbers, expr: Expr) Error!?i64 {
        const question: Question = .{ .file = expr.file, .node = expr.node };
        if (self.constants.get(question)) |known| return known;
        var frame: OpenQuestions.Frame = undefined;
        if (!self.open.enter(&frame, question)) return null;
        defer self.open.leave(&frame);
        const value = try self.findConstant(expr);
        try self.constants.put(self.allocator, question, value);
        return value;
    }

    fn findConstant(self: *Numbers, expr: Expr) Error!?i64 {
        const tree = expr.file.tree;
        switch (expr.tag()) {
            .number_literal => return switch (std.zig.parseNumberLiteral(tree.tokenSlice(tree.nodeMainToken(@enumFromInt(expr.node))))) {
                .int => |value| std.math.cast(i64, value),
                .big_int, .float, .failure => null,
            },
            .char_literal => return switch (std.zig.parseCharLiteral(tree.tokenSlice(tree.nodeMainToken(@enumFromInt(expr.node))))) {
                .success => |codepoint| codepoint,
                .failure => null,
            },
            .grouped_expression => return self.constantOf(expr.at(expr.data().node_and_token[0])),
            .negation => return std.math.negate((try self.constantOf(expr.at(expr.data().node))) orelse return null) catch null,
            .add, .sub, .mul => |tag| {
                const lhs_node, const rhs_node = expr.data().node_and_node;
                const lhs = (try self.constantOf(expr.at(lhs_node))) orelse return null;
                const rhs = (try self.constantOf(expr.at(rhs_node))) orelse return null;
                return switch (tag) {
                    .add => std.math.add(i64, lhs, rhs),
                    .sub => std.math.sub(i64, lhs, rhs),
                    .mul => std.math.mul(i64, lhs, rhs),
                    else => unreachable,
                } catch null;
            },
            .builtin_call_two, .builtin_call_two_comma => {
                const name = type_exprs.builtinCallName(tree, expr.node) orelse return null;
                if (!std.mem.eql(u8, name, "@as")) return null;
                var buffer: [2]Ast.Node.Index = undefined;
                const params = tree.builtinCallParams(&buffer, @enumFromInt(expr.node)) orelse return null;
                if (params.len != 2 or kindOfType(expr.at(params[0]).payloadType()) == .float) return null;
                return self.constantOf(expr.at(params[1]));
            },
            .identifier => {
                const decl = expr.file.containerVarOf(expr.node) orelse return null;
                if (!expr.file.isConst(decl)) return null;
                if (decl.ast.type_node.unwrap()) |type_node| {
                    if (kindOfType(expr.at(type_node).payloadType()) == .float) return null;
                }
                return self.constantOf(expr.at(decl.ast.init_node.unwrap() orelse return null));
            },
            else => return null,
        }
    }
};

/// The input of the `for` that the capture `name_token` takes its values from.
pub fn forInputOf(tree: *const Ast, full_for: Ast.full.For, name_token: Ast.TokenIndex) ?Ast.Node.Index {
    var index: usize = 0;
    var token = full_for.payload_token;
    while (token < name_token) : (token += 1) {
        if (tree.tokenTag(token) == .comma) index += 1;
    }
    return if (index < full_for.ast.inputs.len) full_for.ast.inputs[index] else null;
}

/// True for the length of a value whose declared type is an array or a slice, or a pointer to
/// one of these, and for `x.len` when the source does not show the type of `x`.
pub fn isLength(expr: Expr) bool {
    if (expr.tag() != .field_access) return false;
    const base, const name_token = expr.data().node_and_token;
    if (!std.mem.eql(u8, expr.file.tree.tokenSlice(name_token), "len")) return false;
    if (expr.at(base).isArrayValue()) return true;
    const base_type = (expr.at(base).declaredType() orelse return true).payloadType().pointeeOrSelf();
    return base_type.isArrayType() or base_type.shape() == .slice;
}

fn kindOfType(type_expr: Expr) Kind {
    var current = type_expr;
    for (0..types.max_depth) |_| {
        switch (current.tag()) {
            .identifier => {},
            .field_access => return .unknown,
            else => return .other,
        }
        const tree = current.file.tree;
        const name = tree.tokenSlice(tree.nodeMainToken(@enumFromInt(current.node)));
        if (kindOfPrimitive(name)) |kind| return kind;
        current = (current.aliasInit() orelse return .unknown).payloadType();
    }
    return .unknown;
}

fn kindOfPrimitive(name: []const u8) ?Kind {
    if (std.mem.eql(u8, name, "usize")) return .unsigned_int;
    if (std.mem.eql(u8, name, "isize")) return .signed_int;
    if (std.mem.eql(u8, name, "comptime_int")) return .int;
    if (std.mem.eql(u8, name, "bool") or std.mem.eql(u8, name, "void") or std.mem.eql(u8, name, "type")) return .other;
    if (std.mem.eql(u8, name, "anytype") or std.mem.eql(u8, name, "anyerror")) return .unknown;
    for ([_][]const u8{ "f16", "f32", "f64", "f80", "f128", "c_longdouble", "comptime_float" }) |float| {
        if (std.mem.eql(u8, name, float)) return .float;
    }
    for ([_][]const u8{ "c_ushort", "c_uint", "c_ulong", "c_ulonglong" }) |unsigned| {
        if (std.mem.eql(u8, name, unsigned)) return .unsigned_int;
    }
    for ([_][]const u8{ "c_short", "c_int", "c_long", "c_longlong" }) |signed| {
        if (std.mem.eql(u8, name, signed)) return .signed_int;
    }
    if (std.mem.eql(u8, name, "c_char")) return .int;
    if (name.len < 2 or (name[0] != 'u' and name[0] != 'i')) return null;
    for (name[1..]) |c| {
        if (!std.ascii.isDigit(c)) return null;
    }
    return if (name[0] == 'u') .unsigned_int else .signed_int;
}

const Source = @import("../source.zig").Source;

/// Checks the kind and the constant value of `expr`, the initializer of the last `const` in `f`.
fn expectNumber(declarations: []const u8, expr_text: []const u8, kind: Kind, value: ?i64) !void {
    const allocator = std.testing.allocator;
    const code = try std.fmt.allocPrintSentinel(allocator, "{s}\nfn f(u: u8, i: i32, x: f32, any: anytype, s: []const u8, o: ?u16, list: *const List, id: Id) void {{\n const local = 3;\n for (s, 0..) |c, n| {{ if (o) |v| {{ const result = {s}; }} }}\n}}\n", .{ declarations, expr_text }, 0);
    defer allocator.free(code);
    var src = Source.init(allocator, "test.zig", code);
    defer src.deinit();
    const tree = try src.ast();
    try std.testing.expectEqual(0, tree.errors.len);
    const init_node = for (tree.nodes.items(.tag), 0..) |tag, node| {
        if (tag != .simple_var_decl) continue;
        const decl = tree.fullVarDecl(@enumFromInt(node)) orelse unreachable;
        if (std.mem.eql(u8, tree.tokenSlice(decl.ast.mut_token + 1), "result")) break decl.ast.init_node.unwrap() orelse unreachable;
    } else unreachable;
    const expr = (try src.semantics()).expr(@intFromEnum(init_node));
    errdefer std.debug.print("expression: {s}\n", .{expr_text});
    var reader: Numbers = .init(allocator);
    defer reader.deinit();
    try std.testing.expectEqual(kind, try reader.kindOf(expr));
    try std.testing.expectEqual(value, try reader.constantOf(expr));
}

const test_declarations =
    \\const Id = u32;
    \\const List = struct { items: []u8, count: usize, ratio: f64, mode: Mode, buffer: [4]u8 };
    \\const Mode = enum { fast };
    \\const limit = 10;
    \\const half = limit - 5;
    \\const typed: i8 = -3;
    \\const scale: f32 = 2;
    \\const loop_a = loop_b;
    \\const loop_b = loop_a;
    \\var changing: u8 = 1;
;

test "the kind of number that an expression holds" {
    const cases = [_]struct { []const u8, Kind }{
        .{ "u", .unsigned_int },              .{ "i", .signed_int },
        .{ "x", .float },                     .{ "any", .unknown },
        .{ "s", .other },                     .{ "o", .unsigned_int },
        .{ "id", .unsigned_int },             .{ "s.len", .unsigned_int },
        .{ "list.items.len", .unsigned_int }, .{ "list.buffer.len", .unsigned_int },
        .{ "list.count", .unsigned_int },     .{ "list.ratio", .float },
        .{ "list.mode", .other },             .{ "any.len", .unsigned_int },
        .{ "c", .unsigned_int },              .{ "n", .unsigned_int },
        .{ "v", .unsigned_int },              .{ "u + 1", .unsigned_int },
        .{ "1 + i", .signed_int },            .{ "x * 2", .float },
        .{ "@as(i64, u)", .signed_int },      .{ "@min(u, 3)", .unsigned_int },
        .{ "changing", .unsigned_int },       .{ "loop_a", .unknown },
        .{ "1.5", .float },                   .{ "undeclared", .unknown },
        .{ "1 - any", .unknown },             .{ "local * any", .unknown },
        .{ "10 / 2 * any", .unknown },        .{ "any + x", .float },
        .{ "u + any", .int },                 .{ "i + any", .signed_int },
        .{ "@min(u, i)", .int },              .{ "@min(u, any)", .int },
    };
    for (cases) |case| try expectNumber(test_declarations, case[0], case[1], null);
}

test "the value of a constant" {
    const cases = [_]struct { []const u8, Kind, i64 }{
        .{ "12", .int, 12 },                      .{ "0x1F", .int, 31 },
        .{ "'a'", .int, 97 },                     .{ "-(4)", .int, -4 },
        .{ "limit", .int, 10 },                   .{ "half", .int, 5 },
        .{ "limit * 2 + 1", .int, 21 },           .{ "typed", .signed_int, -3 },
        .{ "@as(u8, limit)", .unsigned_int, 10 },
    };
    for (cases) |case| try expectNumber(test_declarations, case[0], case[1], case[2]);
}

test "a value that is not a constant of a container has no constant value" {
    try expectNumber(test_declarations, "local", .int, null);
    try expectNumber(test_declarations, "scale", .float, null);
    try expectNumber(test_declarations, "18446744073709551615", .int, null);
    try expectNumber(test_declarations, "9223372036854775807 + 1", .int, null);
}

test "constants that name the one before them twice take no exponential time" {
    var declarations: std.ArrayList(u8) = .empty;
    defer declarations.deinit(std.testing.allocator);
    try declarations.appendSlice(std.testing.allocator, "const a0 = 0;\n");
    var buffer: [64]u8 = undefined;
    for (1..60) |i| {
        try declarations.appendSlice(std.testing.allocator, try std.fmt.bufPrint(&buffer, "const a{d} = a{d} + a{d};\n", .{ i, i - 1, i - 1 }));
    }
    try expectNumber(declarations.items, "a59", .int, 0);
}
