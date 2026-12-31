//! What a name or an expression holds: a type, a function or another value. The answer comes
//! from the syntax and the declarations of the analyzed files. Where these give none, the
//! spelling of the referenced declaration is read by the convention of the Zig style guide, and
//! a spelling that allows both a type and a value gives `unknown`.

const std = @import("std");
const compat = @import("../compat.zig");
const control_flow = @import("../analysis/control_flow.zig");
const type_exprs = @import("../analysis/type_exprs.zig");
const bindings_mod = @import("../bindings.zig");
const ResolutionStack = @import("../resolution_stack.zig").ResolutionStack;
const types = @import("types.zig");

const Ast = std.zig.Ast;
const Decl = bindings_mod.Decl;
const Expr = types.Expr;
const File = types.File;
const Container = types.Container;

pub const Kind = enum {
    /// A type that has values: a struct with fields, a union, a pointer, a function type, ...
    type,
    /// A struct without fields, or an imported file without fields.
    namespace,
    /// Callable, and the result is not a type.
    function,
    /// Callable, and the result is a type.
    type_function,
    /// Neither a type nor callable.
    value,
    /// Not a type. Its type is not found, so it may be callable.
    value_or_function,
    /// A type or a value that is not called: what a comptime construct may bind.
    type_or_value,
    unknown,
};

const Question = struct {
    about: enum { declaration, type_expr, expr, elements },
    file: *const File,
    /// The name token of a declaration, the node of an expression.
    index: u32,
};

/// An alias takes two questions, one about the declaration and one about its initializer.
const Stack = ResolutionStack(Question, 2 * types.max_depth);

/// The questions of one answer. The stack bounds how deep they nest, and the budget how many
/// there are: a few declarations that each name the one before them in every branch of a
/// `switch` ask a number of questions that grows exponentially.
const Resolver = struct {
    stack: Stack = .{},
    budget: u32 = 1024,

    fn enter(self: *Resolver, frame: *Stack.Frame, question: Question) bool {
        if (self.budget == 0) return false;
        self.budget -= 1;
        return self.stack.enter(frame, question);
    }

    fn leave(self: *Resolver, frame: *const Stack.Frame) void {
        self.stack.leave(frame);
    }
};

/// What the declaration holds.
pub fn declKind(file: *const File, decl: Decl) Kind {
    var resolver: Resolver = .{};
    return declKindAt(&resolver, file, decl);
}

fn declKindAt(stack: *Resolver, file: *const File, decl: Decl) Kind {
    var frame: Stack.Frame = undefined;
    if (!stack.enter(&frame, .{ .about = .declaration, .file = file, .index = decl.name_token })) return .unknown;
    defer stack.leave(&frame);
    return declKindQuestion(stack, file, decl);
}

fn declKindQuestion(stack: *Resolver, file: *const File, decl: Decl) Kind {
    switch (decl.kind) {
        .container_var, .local_var => {
            const full = file.tree.fullVarDecl(@enumFromInt(decl.node)) orelse return .unknown;
            if (full.ast.type_node == .none and full.ast.init_node == .none and file.isConst(full)) {
                return destructuredKind(stack, file, @enumFromInt(decl.node));
            }
            return varKind(stack, file, full);
        },
        .container_fn => return functionKind(file.expr(decl.node)),
        .param => {
            var buffer: [1]Ast.Node.Index = undefined;
            const proto = file.tree.fullFnProto(&buffer, @enumFromInt(decl.node)) orelse return .unknown;
            var params = proto.iterate(file.tree);
            while (params.next()) |param| {
                if (param.name_token != decl.name_token) continue;
                const type_node = param.type_expr orelse return .type_or_value;
                // A caller chooses the value of a parameter, so only its type can make it
                // callable.
                return notCallable(typeKindAt(stack, file.expr(@intFromEnum(type_node))));
            }
            return .unknown;
        },
        .capture => return captureKind(stack, file, decl),
    }
}

fn notCallable(kind: Kind) Kind {
    return if (kind == .value_or_function) .value else kind;
}

/// The kind of one name of `const a, const b = value;`.
fn destructuredKind(stack: *Resolver, file: *const File, variable: Ast.Node.Index) Kind {
    const tree = file.tree;
    for (tree.nodes.items(.tag), 0..) |tag, i| {
        if (tag != .assign_destructure) continue;
        const full = tree.assignDestructure(@enumFromInt(i));
        const index = std.mem.indexOfScalar(Ast.Node.Index, full.ast.variables, variable) orelse continue;
        const value = file.expr(@intFromEnum(full.ast.value_expr));
        var buffer: [2]Ast.Node.Index = undefined;
        if (tree.fullArrayInit(&buffer, full.ast.value_expr)) |tuple| {
            if (index < tuple.ast.elements.len) return exprKindAt(stack, value.at(tuple.ast.elements[index]));
        }
        // The result of a builtin such as `@addWithOverflow` has no types in it. Any other
        // tuple may have, and a function among them is rare.
        return if (type_exprs.builtinCallName(tree, value.node) != null and exprKindAt(stack, value) == .value)
            .value
        else
            .type_or_value;
    }
    return .unknown;
}

fn varKind(stack: *Resolver, file: *const File, full: Ast.full.VarDecl) Kind {
    // Only a `const` and a `comptime var` can hold a type.
    const is_runtime_var = !file.isConst(full) and full.comptime_token == null;
    if (full.ast.type_node.unwrap()) |type_node| {
        const kind = typeKindAt(stack, file.expr(@intFromEnum(type_node)));
        if (kind != .value_or_function) return kind;
        // A variable of a type that is not found is taken for a value unless it is called.
        if (is_runtime_var) return .value;
        const init_node = full.ast.init_node.unwrap() orelse return kind;
        return switch (exprKindAt(stack, file.expr(@intFromEnum(init_node)))) {
            .function, .type_function => .function,
            .value => if (isNameReference(file.tree, init_node)) kind else .value,
            .type, .namespace, .value_or_function, .type_or_value, .unknown => kind,
        };
    }

    const init_node = full.ast.init_node.unwrap() orelse return if (is_runtime_var) .value else .unknown;
    const kind = exprKindAt(stack, file.expr(@intFromEnum(init_node)));
    if (!is_runtime_var) return kind;
    return if (kind == .function or kind == .type_function) kind else .value;
}

/// True for a name, a field, a call or `undefined`, whose value the syntax does not show.
fn isNameReference(tree: *const Ast, node: Ast.Node.Index) bool {
    return switch (tree.nodeTag(node)) {
        .identifier, .field_access, .call, .call_comma, .call_one, .call_one_comma => true,
        else => false,
    };
}

fn functionKind(function: Expr) Kind {
    var buffer: [1]Ast.Node.Index = undefined;
    const proto = function.file.tree.fullFnProto(&buffer, @enumFromInt(function.node)) orelse return .function;
    const return_type = proto.ast.return_type.unwrap() orelse return .function;
    return if (isTypeKeyword(function.at(return_type))) .type_function else .function;
}

fn isTypeKeyword(expr: Expr) bool {
    if (expr.tag() != .identifier) return false;
    const tree = expr.file.tree;
    return std.mem.eql(u8, tree.tokenSlice(tree.nodeMainToken(@enumFromInt(expr.node))), "type");
}

/// What a value of the type that `type_expr` spells holds.
fn typeKindAt(stack: *Resolver, type_expr: Expr) Kind {
    var frame: Stack.Frame = undefined;
    if (!stack.enter(&frame, .{ .about = .type_expr, .file = type_expr.file, .index = type_expr.node })) return .unknown;
    defer stack.leave(&frame);
    return typeKindQuestion(stack, type_expr);
}

fn typeKindQuestion(stack: *Resolver, type_expr: Expr) Kind {
    const tree = type_expr.file.tree;
    const node: Ast.Node.Index = @enumFromInt(type_expr.node);

    if (type_exprs.isFunctionTypeTag(type_expr.tag())) return functionKind(type_expr);
    if (tree.fullPtrType(node)) |pointer| {
        if (pointer.size != .one) return .value;
        const child = typeKindAt(stack, type_expr.at(pointer.ast.child_type));
        return switch (child) {
            .function, .type_function, .value_or_function => child,
            .type, .namespace, .value, .type_or_value, .unknown => .value,
        };
    }
    switch (type_expr.tag()) {
        .identifier => {
            if (isTypeKeyword(type_expr)) return .type;
            if (std.zig.primitives.isPrimitive(tree.tokenSlice(tree.nodeMainToken(node)))) return .value;
            const target = type_expr.aliasInit() orelse {
                // A type that the file binds, such as `T`, against one that is not found.
                return if (type_expr.file.declOf(type_expr.node) == null) .value_or_function else .value;
            };
            return typeKindAt(stack, target);
        },
        .field_access => {
            const base, const name_token = type_expr.data().node_and_token;
            const holder = type_expr.at(base).container() orelse return .value_or_function;
            const name = types.identifierName(tree, name_token) orelse return .value_or_function;
            return typeKindAt(stack, holder.aliasInit(name) orelse return .value_or_function);
        },
        .optional_type => {
            const child = typeKindAt(stack, type_expr.at(type_expr.data().node));
            return switch (child) {
                // `?type` holds a type or null, which neither naming style contradicts.
                .type => .unknown,
                .function, .type_function, .value_or_function => child,
                .namespace, .value, .type_or_value, .unknown => .value,
            };
        },
        .grouped_expression => return typeKindAt(stack, type_expr.at(type_expr.data().node_and_token[0])),
        .builtin_call, .builtin_call_comma, .builtin_call_two, .builtin_call_two_comma => return builtinTypeKind(stack, type_expr),
        else => return .value,
    }
}

/// What a value of the type that a builtin gives holds.
fn builtinTypeKind(stack: *Resolver, type_expr: Expr) Kind {
    const tree = type_expr.file.tree;
    const name = type_exprs.builtinCallName(tree, type_expr.node) orelse return .value;
    var buffer: [2]Ast.Node.Index = undefined;
    const params = tree.builtinCallParams(&buffer, @enumFromInt(type_expr.node)) orelse return .value;
    if (std.mem.eql(u8, name, "@TypeOf") and params.len == 1) {
        return switch (exprKindAt(stack, type_expr.at(params[0]))) {
            .function, .type_function, .value_or_function => .value_or_function,
            .type, .namespace, .value, .type_or_value, .unknown => .value,
        };
    }
    for ([_][]const u8{ "@FieldType", "@field", "@Type" }) |any_type| {
        if (std.mem.eql(u8, name, any_type)) return .value_or_function;
    }
    return .value;
}

/// What the expression evaluates to.
fn exprKindAt(stack: *Resolver, expr: Expr) Kind {
    var frame: Stack.Frame = undefined;
    if (!stack.enter(&frame, .{ .about = .expr, .file = expr.file, .index = expr.node })) return .unknown;
    defer stack.leave(&frame);
    return exprKindQuestion(stack, expr);
}

fn exprKindQuestion(stack: *Resolver, expr: Expr) Kind {
    const tree = expr.file.tree;
    const node: Ast.Node.Index = @enumFromInt(expr.node);
    const node_tag = expr.tag();

    if (type_exprs.isTypeDefinitionTag(node_tag)) return containerKind(.{ .file = expr.file, .node = expr.node });
    if (type_exprs.isFunctionTypeTag(node_tag) or type_exprs.isTypeConstructorTag(node_tag)) return .type;
    if (compat.isArrayMultTag(node_tag)) return .value;

    switch (node_tag) {
        .identifier => return identifierKind(stack, expr),
        .field_access => return fieldKind(stack, expr),
        .call, .call_comma, .call_one, .call_one_comma => return callKind(stack, expr),
        .builtin_call, .builtin_call_comma, .builtin_call_two, .builtin_call_two_comma => return builtinKind(stack, expr),

        .number_literal,
        .char_literal,
        .string_literal,
        .multiline_string_literal,
        .enum_literal,
        .error_value,
        .struct_init_one,
        .struct_init_one_comma,
        .struct_init_dot_two,
        .struct_init_dot_two_comma,
        .struct_init_dot,
        .struct_init_dot_comma,
        .struct_init,
        .struct_init_comma,
        .array_init_one,
        .array_init_one_comma,
        .array_init_dot_two,
        .array_init_dot_two_comma,
        .array_init_dot,
        .array_init_dot_comma,
        .array_init,
        .array_init_comma,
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
        .array_cat,
        .equal_equal,
        .bang_equal,
        .less_than,
        .greater_than,
        .less_or_equal,
        .greater_or_equal,
        .bool_and,
        .bool_or,
        .bool_not,
        .negation,
        .negation_wrap,
        .bit_not,
        .slice,
        .slice_open,
        .slice_sentinel,
        => return .value,

        .address_of => {
            const operand = exprKindAt(stack, expr.at(expr.data().node));
            return if (operand == .function or operand == .type_function) operand else .value;
        },
        .deref, .array_access => {
            const declared = expr.declaredType() orelse {
                if (node_tag == .deref) return .unknown;
                return accessedElementKind(stack, expr);
            };
            return typeKindAt(stack, declared);
        },
        .@"try", .@"comptime" => return exprKindAt(stack, expr.at(expr.data().node)),
        .grouped_expression, .unwrap_optional => {
            if (type_exprs.isTypeInfoDerivedExpr(tree, expr.node)) return .type;
            return exprKindAt(stack, expr.at(expr.data().node_and_token[0]));
        },
        .@"catch", .@"orelse" => {
            const lhs, const rhs = expr.data().node_and_node;
            var join: Join = .{ .stack = stack };
            join.add(expr.at(lhs));
            join.add(expr.at(rhs));
            return join.result();
        },
        .@"if", .if_simple => {
            const full = tree.fullIf(node) orelse return .unknown;
            var join: Join = .{ .stack = stack, .needs_all = true };
            join.add(expr.at(full.ast.then_expr));
            join.add(expr.at(full.ast.else_expr.unwrap() orelse return .unknown));
            return join.result();
        },
        .@"switch", .switch_comma => {
            const full = tree.switchFull(node);
            const on_type_info = type_exprs.isTypeInfoBaseExpr(tree, @intFromEnum(full.ast.condition));
            var join: Join = .{ .stack = stack, .needs_all = true };
            for (full.ast.cases) |case_node| {
                const case = tree.fullSwitchCase(case_node) orelse return .unknown;
                const target = expr.at(case.ast.target_expr);
                if (on_type_info and type_exprs.isTypeInfoPayloadField(tree, case.payload_token, target.node)) {
                    join.addKind(.type);
                } else join.add(target);
            }
            return join.result();
        },
        .block_two, .block_two_semicolon, .block, .block_semicolon => return blockKind(stack, expr),
        else => return .unknown,
    }
}

/// The kind of an expression with several possible results. Where peer types must unify, one
/// result of a known kind tells the kind of the others. The branches of a condition that is
/// known at compile time, and the elements of a tuple, need not have one kind: there the kind
/// of every result must be known.
const Join = struct {
    stack: *Resolver,
    needs_all: bool = false,
    kind: ?Kind = null,
    conflict: bool = false,
    has_unknown: bool = false,
    /// `null` or `undefined`, which also fit an optional type.
    has_empty: bool = false,
    /// `void` or `{}`, which stand for what a target or an option does not have.
    has_placeholder: bool = false,

    fn add(self: *Join, branch: Expr) void {
        const tree = branch.file.tree;
        if (control_flow.neverYieldsValue(tree, branch.node) or type_exprs.isCompileErrorExpr(tree, branch.node)) return;
        var buffer: [2]Ast.Node.Index = undefined;
        if (tree.blockStatements(&buffer, @enumFromInt(branch.node))) |statements| {
            if (statements.len == 0) {
                self.has_placeholder = true;
                return;
            }
        }
        if (branch.tag() == .identifier) {
            const name = tree.tokenSlice(tree.nodeMainToken(@enumFromInt(branch.node)));
            if (std.mem.eql(u8, name, "null") or std.mem.eql(u8, name, "undefined")) {
                self.has_empty = true;
                return;
            }
            if (std.mem.eql(u8, name, "void")) {
                self.has_placeholder = true;
                return;
            }
        }
        self.addKind(exprKindAt(self.stack, branch));
    }

    fn addKind(self: *Join, kind: Kind) void {
        if (kind == .unknown or kind == .type_or_value) {
            self.has_unknown = true;
            return;
        }
        const current = self.kind orelse {
            self.kind = kind;
            return;
        };
        if (current == kind) return;
        if (isOneOf(current, kind, .type, .namespace)) {
            self.kind = .type;
        } else if (isOneOf(current, kind, .value, .value_or_function)) {
            self.kind = .value_or_function;
        } else if (isOneOf(current, kind, .function, .value_or_function)) {
            self.kind = .function;
        } else {
            self.conflict = true;
        }
    }

    fn isOneOf(a: Kind, b: Kind, first: Kind, second: Kind) bool {
        return (a == first and b == second) or (a == second and b == first);
    }

    fn result(self: Join) Kind {
        if (self.conflict or (self.needs_all and self.has_unknown)) return .unknown;
        const kind = self.kind orelse {
            return if (self.has_placeholder and !self.has_unknown) .type else .unknown;
        };
        if (self.has_empty and (kind == .type or kind == .namespace)) return .unknown;
        return kind;
    }
};

/// The results of a labeled block are the operands of the `break`s that name it. A block without
/// a label gives `void`.
fn blockKind(stack: *Resolver, expr: Expr) Kind {
    const tree = expr.file.tree;
    const node: Ast.Node.Index = @enumFromInt(expr.node);
    const brace = tree.nodeMainToken(node);
    if (brace < 2 or tree.tokenTag(brace - 1) != .colon or tree.tokenTag(brace - 2) != .identifier) return .value;
    const label = tree.tokenSlice(brace - 2);
    const last = tree.lastToken(node);

    var join: Join = .{ .stack = stack, .needs_all = true };
    for (tree.nodes.items(.tag), 0..) |tag, i| {
        if (tag != .@"break") continue;
        const break_node: Ast.Node.Index = @enumFromInt(i);
        const token = tree.nodeMainToken(break_node);
        if (token < brace or token > last or isInNestedFunction(tree, token, brace, last)) continue;
        const label_token, const operand = tree.nodeData(break_node).opt_token_and_opt_node;
        if (!std.mem.eql(u8, tree.tokenSlice(label_token.unwrap() orelse continue), label)) continue;
        join.add(expr.at(operand.unwrap() orelse continue));
    }
    return join.result();
}

/// True when `token` lies in a function that is declared between `first` and `last`, where
/// the same label is another label.
fn isInNestedFunction(tree: *const Ast, token: Ast.TokenIndex, first: Ast.TokenIndex, last: Ast.TokenIndex) bool {
    for (tree.nodes.items(.tag), 0..) |tag, i| {
        if (tag != .fn_decl) continue;
        const start = tree.firstToken(@enumFromInt(i));
        if (start <= first or start > last) continue;
        if (token >= start and token <= tree.lastToken(@enumFromInt(i))) return true;
    }
    return false;
}

fn containerKind(container: Container) Kind {
    const tree = container.file.tree;
    if (container.node != 0 and tree.tokenTag(tree.nodeMainToken(@enumFromInt(container.node))) != .keyword_struct) {
        return .type;
    }
    var buffer: [2]Ast.Node.Index = undefined;
    for (container.members(&buffer)) |member| {
        if (tree.fullContainerField(member) != null) return .type;
    }
    return .namespace;
}

fn identifierKind(stack: *Resolver, expr: Expr) Kind {
    const tree = expr.file.tree;
    const token = tree.nodeMainToken(@enumFromInt(expr.node));
    const name = tree.tokenSlice(token);
    for ([_][]const u8{ "true", "false", "null", "undefined" }) |value_name| {
        if (std.mem.eql(u8, name, value_name)) return .value;
    }
    if (std.zig.primitives.isPrimitive(name)) return .type;
    const decl = expr.file.declOf(expr.node) orelse return spelledKind(tree, token);
    return declKindAt(stack, expr.file, decl);
}

/// The kind that the name of an unresolved declaration tells.
fn spelledKind(tree: *const Ast, token: Ast.TokenIndex) Kind {
    const name = types.identifierName(tree, token) orelse return .unknown;
    // The suffix of a C type alias, such as `pid_t`, also ends names such as `delta_t`.
    if (std.mem.endsWith(u8, name, "_t")) return .unknown;
    // TitleCase names a type, but also a field or a function of another convention, and
    // ALL-CAPS names both C types and C constants.
    if (name.len == 0 or !std.ascii.isLower(name[0])) return .unknown;
    // Only a name without underscores is camelCase: `default_PATH` names a value.
    if (std.mem.indexOfScalar(u8, name, '_') != null) return .value;
    for (name[1..]) |c| {
        if (std.ascii.isUpper(c)) return .function;
    }
    return .value;
}

fn fieldKind(stack: *Resolver, expr: Expr) Kind {
    const tree = expr.file.tree;
    if (type_exprs.isTypeInfoDerivedExpr(tree, expr.node)) return .type;
    const base_node, const name_token = expr.data().node_and_token;
    const base = expr.at(base_node);
    const name = types.identifierName(tree, name_token) orelse return .unknown;

    if (base.container()) |holder| return memberKind(stack, holder, name) orelse .unknown;
    if (base.declaredType()) |base_type| {
        if (base_type.pointeeOrSelf().container()) |holder| {
            if (holder.fieldType(name)) |field_type| return typeKindAt(stack, field_type);
            if (holder.function(name)) |function| return functionKind(function);
        }
    }
    // The fields of `std.builtin.Type` with a type, such as `field.type`, also reach a
    // declaration through a capture or a constant that holds reflection metadata.
    if (type_exprs.isTypeInfoTypeField(name)) return .unknown;
    return spelledKind(tree, name_token);
}

fn memberKind(stack: *Resolver, holder: Container, name: []const u8) ?Kind {
    if (holder.varDecl(name)) |full| return varKind(stack, holder.file, full);
    if (holder.function(name)) |function| return functionKind(function);
    const tree = holder.file.tree;
    var buffer: [2]Ast.Node.Index = undefined;
    for (holder.members(&buffer)) |member| {
        const field = tree.fullContainerField(member) orelse continue;
        const field_name = types.identifierName(tree, field.ast.main_token) orelse continue;
        // A tag of an enum or of a union.
        if (std.mem.eql(u8, field_name, name)) return .value;
    }
    return null;
}

fn callKind(stack: *Resolver, expr: Expr) Kind {
    const tree = expr.file.tree;
    var buffer: [1]Ast.Node.Index = undefined;
    const call = tree.fullCall(&buffer, @enumFromInt(expr.node)) orelse return .unknown;
    const callee = expr.at(call.ast.fn_expr);
    const name_token: ?Ast.TokenIndex = switch (callee.tag()) {
        .identifier => tree.nodeMainToken(call.ast.fn_expr),
        .field_access => callee.data().node_and_token[1],
        else => null,
    };
    const spelled: Kind = if (name_token) |token| spelledKind(tree, token) else .unknown;

    if (exprKindAt(stack, callee) == .type_function) {
        if (expr.container()) |result| return containerKind(result);
        // A function in camelCase may return a namespace.
        return if (spelled == .function or spelled == .value) .unknown else .type;
    }
    if (expr.callee()) |resolved| {
        var proto_buffer: [1]Ast.Node.Index = undefined;
        const function = resolved.function;
        const proto = function.file.tree.fullFnProto(&proto_buffer, @enumFromInt(function.node)) orelse return .unknown;
        const return_type = function.at(proto.ast.return_type.unwrap() orelse return .value);
        // An error union does not change the kind, but `?type` differs from `type`.
        const payload = if (return_type.tag() == .error_union)
            return_type.at(return_type.data().node_and_node[1])
        else
            return_type;
        return typeKindAt(stack, payload);
    }
    // A function in TitleCase may return a type, or a value of another convention.
    return switch (spelled) {
        .value, .function => .value,
        .type, .namespace, .type_function, .value_or_function, .type_or_value, .unknown => .unknown,
    };
}

fn builtinKind(stack: *Resolver, expr: Expr) Kind {
    const tree = expr.file.tree;
    const name = type_exprs.builtinCallName(tree, expr.node) orelse return .unknown;
    if (type_exprs.isTypeFactoryBuiltin(name)) return .type;

    var buffer: [2]Ast.Node.Index = undefined;
    const params = tree.builtinCallParams(&buffer, @enumFromInt(expr.node)) orelse return .unknown;
    if (std.mem.eql(u8, name, "@import")) {
        // A file that is not analyzed, such as a package, is taken for a namespace.
        return containerKind(expr.container() orelse return .namespace);
    }
    if (std.mem.eql(u8, name, "@cImport")) return .namespace;
    if (std.mem.eql(u8, name, "@This")) return containerKind(expr.container() orelse return .unknown);
    if (std.mem.eql(u8, name, "@as") or std.mem.eql(u8, name, "@extern")) {
        if (params.len == 0) return .unknown;
        return typeKindAt(stack, expr.at(params[0]));
    }
    for ([_][]const u8{ "@field", "@call", "@compileError" }) |unknown_name| {
        if (std.mem.eql(u8, name, unknown_name)) return .unknown;
    }
    return .value;
}

/// The kind of the elements of an array, a slice or a tuple.
fn elementKind(stack: *Resolver, expr: Expr) Kind {
    var frame: Stack.Frame = undefined;
    if (!stack.enter(&frame, .{ .about = .elements, .file = expr.file, .index = expr.node })) return .unknown;
    defer stack.leave(&frame);
    return elementsQuestion(stack, expr);
}

fn elementsQuestion(stack: *Resolver, expr: Expr) Kind {
    const tree = expr.file.tree;
    var buffer: [2]Ast.Node.Index = undefined;
    if (tree.fullArrayInit(&buffer, @enumFromInt(expr.node))) |array| {
        if (array.ast.type_expr.unwrap()) |type_node| {
            const element = expr.at(type_node).elementType() orelse return .unknown;
            return typeKindAt(stack, element);
        }
        var join: Join = .{ .stack = stack, .needs_all = true };
        for (array.ast.elements) |element| join.add(expr.at(element));
        return join.result();
    }
    switch (expr.tag()) {
        .address_of => return elementKind(stack, expr.at(expr.data().node)),
        .grouped_expression => return elementKind(stack, expr.at(expr.data().node_and_token[0])),
        .array_cat => {
            const lhs, const rhs = expr.data().node_and_node;
            var join: Join = .{ .stack = stack, .needs_all = true };
            join.addKind(elementKind(stack, expr.at(lhs)));
            join.addKind(elementKind(stack, expr.at(rhs)));
            return join.result();
        },
        .slice, .slice_open, .slice_sentinel => {
            const slice = tree.fullSlice(@enumFromInt(expr.node)) orelse return .unknown;
            return elementKind(stack, expr.at(slice.ast.sliced));
        },
        else => {},
    }
    if (expr.declaredType()) |declared| {
        const element = declared.pointeeOrSelf().elementType() orelse return .unknown;
        return typeKindAt(stack, element);
    }
    return elementKind(stack, expr.aliasInit() orelse return .unknown);
}

/// The kind of `base[index]`: of one element when the base is a tuple and the index a number.
fn accessedElementKind(stack: *Resolver, expr: Expr) Kind {
    const tree = expr.file.tree;
    const base_node, const index_node = expr.data().node_and_node;
    const base = expr.at(base_node);
    const tuple_expr = base.aliasInit() orelse base;
    var buffer: [2]Ast.Node.Index = undefined;
    if (tree.nodeTag(index_node) == .number_literal) {
        if (tuple_expr.file.tree.fullArrayInit(&buffer, @enumFromInt(tuple_expr.node))) |tuple| {
            const literal = tree.tokenSlice(tree.nodeMainToken(index_node));
            const index = std.fmt.parseInt(usize, literal, 0) catch return .unknown;
            if (tuple.ast.type_expr == .none and index < tuple.ast.elements.len) {
                return exprKindAt(stack, tuple_expr.at(tuple.ast.elements[index]));
            }
        }
    }
    return elementKind(stack, base);
}

fn captureKind(stack: *Resolver, file: *const File, decl: Decl) Kind {
    const tree = file.tree;
    const node: Ast.Node.Index = @enumFromInt(decl.node);
    const by_pointer = tree.tokenTag(decl.name_token - 1) == .asterisk;
    const first_token = decl.name_token - @intFromBool(by_pointer);

    switch (tree.nodeTag(node)) {
        .@"if", .if_simple => {
            const full = tree.fullIf(node) orelse return .unknown;
            if (full.error_token == decl.name_token) return .value;
            // The source cannot mark an `if` over a comptime-known optional type as comptime.
            return payloadKind(stack, file.expr(@intFromEnum(full.ast.cond_expr)), decl, .{ .may_be_comptime = true });
        },
        .@"while", .while_simple, .while_cont => {
            const full = tree.fullWhile(node) orelse return .unknown;
            if (full.error_token == decl.name_token) return .value;
            const is_inline = full.inline_token != null;
            return payloadKind(stack, file.expr(@intFromEnum(full.ast.cond_expr)), decl, .{ .is_comptime = is_inline });
        },
        .@"for", .for_simple => {
            const full = tree.fullFor(node) orelse return .unknown;
            var index: usize = 0;
            var token = full.payload_token;
            while (token < first_token) : (token += 1) {
                if (tree.tokenTag(token) == .comma) index += 1;
            }
            if (index >= full.ast.inputs.len) return .unknown;
            const input = file.expr(@intFromEnum(full.ast.inputs[index]));
            if (input.tag() == .for_range) return .value;
            const element = notCallable(elementKind(stack, input));
            // A pointer to a `type` is a value, but its name usually tells what it points to.
            if (by_pointer) return if (element == .type) .type_or_value else .value;
            if (element != .unknown) return element;
            const may_bind_type = full.inline_token != null or inComptimeScope(file, decl);
            return if (may_bind_type) .type_or_value else .value;
        },
        .switch_case_one,
        .switch_case_inline_one,
        .switch_case,
        .switch_case_inline,
        => return switchCaptureKind(stack, file, decl),
        // The error of a `catch` or of an `errdefer`.
        else => return .value,
    }
}

const Binding = struct {
    /// The construct is marked `inline`.
    is_comptime: bool = false,
    /// The source cannot mark an `if` over a comptime-known optional type as comptime.
    may_be_comptime: bool = false,
};

/// The capture of the payload of an optional or of an error union.
fn payloadKind(stack: *Resolver, operand: Expr, decl: Decl, binding: Binding) Kind {
    if (operand.declaredType()) |declared| return notCallable(typeKindAt(stack, declared.payloadType()));
    const kind = exprKindAt(stack, operand);
    if (kind == .type or kind == .function or kind == .type_function) return kind;
    if (binding.is_comptime or inComptimeScope(operand.file, decl)) return .type_or_value;
    // In code that runs, a function in camelCase gives a value.
    if (isValueCall(operand)) return .value;
    return if (binding.may_be_comptime) .type_or_value else .value;
}

/// True for a call of a function that the convention names as one that returns no type.
fn isValueCall(expr: Expr) bool {
    const tree = expr.file.tree;
    var buffer: [1]Ast.Node.Index = undefined;
    const call = tree.fullCall(&buffer, @enumFromInt(expr.node)) orelse return false;
    const name_token = switch (tree.nodeTag(call.ast.fn_expr)) {
        .identifier => tree.nodeMainToken(call.ast.fn_expr),
        .field_access => tree.nodeData(call.ast.fn_expr).node_and_token[1],
        else => return false,
    };
    const spelled = spelledKind(tree, name_token);
    return spelled == .value or spelled == .function;
}

fn switchCaptureKind(stack: *Resolver, file: *const File, decl: Decl) Kind {
    const tree = file.tree;
    const case_node: Ast.Node.Index = @enumFromInt(decl.node);
    const case = tree.fullSwitchCase(case_node) orelse return .unknown;
    const payload = case.payload_token orelse return .unknown;
    // The second capture is the tag of the union.
    const first = payload + @intFromBool(tree.tokenTag(payload) == .asterisk);
    if (decl.name_token != first) return .value;

    const full = for (tree.nodes.items(.tag), 0..) |tag, i| {
        if (tag != .@"switch" and tag != .switch_comma) continue;
        const candidate = tree.switchFull(@enumFromInt(i));
        if (std.mem.indexOfScalar(Ast.Node.Index, candidate.ast.cases, case_node) != null) break candidate;
    } else return .unknown;

    const condition = file.expr(@intFromEnum(full.ast.condition));
    if (type_exprs.isTypeInfoBaseExpr(tree, condition.node)) return .value;
    const condition_kind = exprKindAt(stack, condition);
    if (condition_kind == .type or condition_kind == .namespace) return .type;
    if (condition.declaredType()) |declared| {
        const holder = declared.pointeeOrSelf().container() orelse return .value;
        if (!holder.isUnion()) return .value;
        return unionPayloadKind(stack, holder, tree, case.ast.values);
    }
    return .type_or_value;
}

/// The payload that a prong of a `switch` on a union captures. Only a union with a field of
/// type `type` can bind a type.
fn unionPayloadKind(stack: *Resolver, holder: Container, tree: *const Ast, values: []const Ast.Node.Index) Kind {
    var buffer: [2]Ast.Node.Index = undefined;
    const holds_types = for (holder.members(&buffer)) |member| {
        const field = holder.file.tree.fullContainerField(member) orelse continue;
        const type_node = field.ast.type_expr.unwrap() orelse continue;
        if (isTypeKeyword(holder.file.expr(@intFromEnum(type_node)))) break true;
    } else false;
    const mixed: Kind = if (holds_types) .type_or_value else .value;
    // `else` and ranges name no field.
    if (values.len == 0) return mixed;

    var join: Join = .{ .stack = stack, .needs_all = true };
    for (values) |value| {
        const name_token = switch (tree.nodeTag(value)) {
            .enum_literal => tree.nodeMainToken(value),
            .field_access => tree.nodeData(value).node_and_token[1],
            else => return mixed,
        };
        const name = types.identifierName(tree, name_token) orelse return mixed;
        join.addKind(notCallable(typeKindAt(stack, holder.fieldType(name) orelse return mixed)));
    }
    const kind = join.result();
    return if (kind == .unknown) mixed else kind;
}

/// True under `comptime`, outside of functions and in a function that returns a type, where
/// plain constructs may bind types.
fn inComptimeScope(file: *const File, decl: Decl) bool {
    for (file.comptime_ranges) |range| {
        if (decl.name_token >= range.first and decl.name_token <= range.last) return true;
    }
    const function = file.bindings.enclosingFunction(decl.scope) orelse return true;
    return functionKind(file.expr(function)) == .type_function;
}
