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

/// What the declaration holds.
pub fn declKind(file: *const File, decl: Decl) Kind {
    var stack: Stack = .{};
    return declKindAt(&stack, file, decl);
}

fn declKindAt(stack: *Stack, file: *const File, decl: Decl) Kind {
    var frame: Stack.Frame = undefined;
    if (!stack.enter(&frame, .{ .about = .declaration, .file = file, .index = decl.name_token })) return .unknown;
    defer stack.leave(&frame);
    return declKindQuestion(stack, file, decl);
}

fn declKindQuestion(stack: *Stack, file: *const File, decl: Decl) Kind {
    switch (decl.kind) {
        .container_var, .local_var => {
            const full = file.tree.fullVarDecl(@enumFromInt(decl.node)) orelse return .unknown;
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
                return typeKindAt(stack, file.expr(@intFromEnum(type_node)));
            }
            return .unknown;
        },
        .capture => return captureKind(stack, file, decl),
    }
}

fn varKind(stack: *Stack, file: *const File, full: Ast.full.VarDecl) Kind {
    if (full.ast.type_node.unwrap()) |type_node| return typeKindAt(stack, file.expr(@intFromEnum(type_node)));

    // Only a `const` and a `comptime var` can hold a type.
    const is_runtime_var = !file.isConst(full) and full.comptime_token == null;
    const init_node = full.ast.init_node.unwrap() orelse return if (is_runtime_var) .value else .unknown;
    const kind = exprKindAt(stack, file.expr(@intFromEnum(init_node)));
    if (!is_runtime_var) return kind;
    return if (kind == .function or kind == .type_function) kind else .value;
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
fn typeKindAt(stack: *Stack, type_expr: Expr) Kind {
    var frame: Stack.Frame = undefined;
    if (!stack.enter(&frame, .{ .about = .type_expr, .file = type_expr.file, .index = type_expr.node })) return .unknown;
    defer stack.leave(&frame);
    return typeKindQuestion(stack, type_expr);
}

fn typeKindQuestion(stack: *Stack, type_expr: Expr) Kind {
    const tree = type_expr.file.tree;
    const node: Ast.Node.Index = @enumFromInt(type_expr.node);

    if (type_exprs.isFunctionTypeTag(type_expr.tag())) return functionKind(type_expr);
    if (tree.fullPtrType(node)) |pointer| {
        if (pointer.size != .one) return .value;
        const child = typeKindAt(stack, type_expr.at(pointer.ast.child_type));
        return if (child == .function or child == .type_function) child else .value;
    }
    switch (type_expr.tag()) {
        .identifier => {
            if (isTypeKeyword(type_expr)) return .type;
            const target = type_expr.aliasInit() orelse return .value;
            return typeKindAt(stack, target);
        },
        .field_access => {
            const base, const name_token = type_expr.data().node_and_token;
            const holder = type_expr.at(base).container() orelse return .value;
            const name = types.identifierName(tree, name_token) orelse return .value;
            return typeKindAt(stack, holder.aliasInit(name) orelse return .value);
        },
        .optional_type => return switch (typeKindAt(stack, type_expr.at(type_expr.data().node))) {
            // `?type` holds a type or null, which neither naming style contradicts.
            .type => .unknown,
            .function => .function,
            .type_function => .type_function,
            .namespace, .value, .type_or_value, .unknown => .value,
        },
        .grouped_expression => return typeKindAt(stack, type_expr.at(type_expr.data().node_and_token[0])),
        else => return .value,
    }
}

/// What the expression evaluates to.
fn exprKindAt(stack: *Stack, expr: Expr) Kind {
    var frame: Stack.Frame = undefined;
    if (!stack.enter(&frame, .{ .about = .expr, .file = expr.file, .index = expr.node })) return .unknown;
    defer stack.leave(&frame);
    return exprKindQuestion(stack, expr);
}

fn exprKindQuestion(stack: *Stack, expr: Expr) Kind {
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
                if (node_tag == .deref) return .value;
                return elementKind(stack, expr.at(expr.data().node_and_node[0]));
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
            var join: Join = .{ .stack = stack };
            join.add(expr.at(full.ast.then_expr));
            join.add(expr.at(full.ast.else_expr.unwrap() orelse return .unknown));
            return join.result();
        },
        .@"switch", .switch_comma => {
            const full = tree.switchFull(node);
            const on_type_info = type_exprs.isTypeInfoBaseExpr(tree, @intFromEnum(full.ast.condition));
            var join: Join = .{ .stack = stack };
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

/// The kind of an expression with several possible results. Peer types must unify, so one
/// result of a known kind tells the kind of the others, and a result of an unknown kind does
/// not contradict it.
const Join = struct {
    stack: *Stack,
    kind: ?Kind = null,
    conflict: bool = false,
    /// `null` or `undefined`, which also fit an optional type.
    has_empty: bool = false,
    has_void: bool = false,

    fn add(self: *Join, branch: Expr) void {
        const tree = branch.file.tree;
        if (control_flow.neverYieldsValue(tree, branch.node)) return;
        if (branch.tag() == .identifier) {
            const name = tree.tokenSlice(tree.nodeMainToken(@enumFromInt(branch.node)));
            if (std.mem.eql(u8, name, "null") or std.mem.eql(u8, name, "undefined")) {
                self.has_empty = true;
                return;
            }
            // `else void` stands for a declaration that a target or an option does not have.
            if (std.mem.eql(u8, name, "void")) {
                self.has_void = true;
                return;
            }
        }
        self.addKind(exprKindAt(self.stack, branch));
    }

    fn addKind(self: *Join, kind: Kind) void {
        if (kind == .unknown or kind == .type_or_value) return;
        const current = self.kind orelse {
            self.kind = kind;
            return;
        };
        if (current == kind) return;
        if ((current == .type and kind == .namespace) or (current == .namespace and kind == .type)) {
            self.kind = .type;
        } else {
            self.conflict = true;
        }
    }

    fn result(self: Join) Kind {
        const kind = self.kind orelse return if (self.has_void) .type else .unknown;
        if (self.conflict) return .unknown;
        if (self.has_empty and (kind == .type or kind == .namespace)) return .unknown;
        return kind;
    }
};

/// The results of a labeled block are the operands of the `break`s that name it. A block without
/// a label gives `void`.
fn blockKind(stack: *Stack, expr: Expr) Kind {
    const tree = expr.file.tree;
    const node: Ast.Node.Index = @enumFromInt(expr.node);
    const brace = tree.nodeMainToken(node);
    if (brace < 2 or tree.tokenTag(brace - 1) != .colon or tree.tokenTag(brace - 2) != .identifier) return .value;
    const label = tree.tokenSlice(brace - 2);
    const last = tree.lastToken(node);

    var join: Join = .{ .stack = stack };
    for (tree.nodes.items(.tag), 0..) |tag, i| {
        if (tag != .@"break") continue;
        const break_node: Ast.Node.Index = @enumFromInt(i);
        const token = tree.nodeMainToken(break_node);
        if (token < brace or token > last) continue;
        const label_token, const operand = tree.nodeData(break_node).opt_token_and_opt_node;
        if (!std.mem.eql(u8, tree.tokenSlice(label_token.unwrap() orelse continue), label)) continue;
        join.add(expr.at(operand.unwrap() orelse continue));
    }
    return join.result();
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

fn identifierKind(stack: *Stack, expr: Expr) Kind {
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
    // A C type alias, such as `pid_t`.
    if (std.mem.endsWith(u8, name, "_t")) return .type;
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

fn fieldKind(stack: *Stack, expr: Expr) Kind {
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

fn memberKind(stack: *Stack, holder: Container, name: []const u8) ?Kind {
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

fn callKind(stack: *Stack, expr: Expr) Kind {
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
        return typeKindAt(stack, return_type.payloadType());
    }
    // A function in TitleCase may return a type, or a value of another convention.
    return switch (spelled) {
        .value, .function => .value,
        .type, .namespace, .type_function, .type_or_value, .unknown => .unknown,
    };
}

fn builtinKind(stack: *Stack, expr: Expr) Kind {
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
fn elementKind(stack: *Stack, expr: Expr) Kind {
    var frame: Stack.Frame = undefined;
    if (!stack.enter(&frame, .{ .about = .elements, .file = expr.file, .index = expr.node })) return .unknown;
    defer stack.leave(&frame);
    return elementsQuestion(stack, expr);
}

fn elementsQuestion(stack: *Stack, expr: Expr) Kind {
    const tree = expr.file.tree;
    var buffer: [2]Ast.Node.Index = undefined;
    if (tree.fullArrayInit(&buffer, @enumFromInt(expr.node))) |array| {
        if (array.ast.type_expr.unwrap()) |type_node| {
            const element = expr.at(type_node).elementType() orelse return .unknown;
            return typeKindAt(stack, element);
        }
        var join: Join = .{ .stack = stack };
        for (array.ast.elements) |element| join.add(expr.at(element));
        return join.result();
    }
    switch (expr.tag()) {
        .address_of => return elementKind(stack, expr.at(expr.data().node)),
        .grouped_expression => return elementKind(stack, expr.at(expr.data().node_and_token[0])),
        .array_cat => {
            const lhs, const rhs = expr.data().node_and_node;
            var join: Join = .{ .stack = stack };
            join.addKind(elementKind(stack, expr.at(lhs)));
            join.addKind(elementKind(stack, expr.at(rhs)));
            return join.result();
        },
        else => {},
    }
    if (expr.declaredType()) |declared| {
        const element = declared.pointeeOrSelf().elementType() orelse return .unknown;
        return typeKindAt(stack, element);
    }
    return elementKind(stack, expr.aliasInit() orelse return .unknown);
}

fn captureKind(stack: *Stack, file: *const File, decl: Decl) Kind {
    const tree = file.tree;
    const node: Ast.Node.Index = @enumFromInt(decl.node);
    const by_pointer = tree.tokenTag(decl.name_token - 1) == .asterisk;
    const first_token = decl.name_token - @intFromBool(by_pointer);

    switch (tree.nodeTag(node)) {
        .@"if", .if_simple => {
            const full = tree.fullIf(node) orelse return .unknown;
            if (full.error_token == decl.name_token) return .value;
            // The source cannot mark an `if` over a comptime-known optional type as comptime.
            return payloadKind(stack, file.expr(@intFromEnum(full.ast.cond_expr)), decl, true);
        },
        .@"while", .while_simple, .while_cont => {
            const full = tree.fullWhile(node) orelse return .unknown;
            if (full.error_token == decl.name_token) return .value;
            return payloadKind(stack, file.expr(@intFromEnum(full.ast.cond_expr)), decl, full.inline_token != null);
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
            const element = elementKind(stack, input);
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

/// The capture of the payload of an optional or of an error union.
fn payloadKind(stack: *Stack, operand: Expr, decl: Decl, may_be_comptime: bool) Kind {
    if (operand.declaredType()) |declared| return typeKindAt(stack, declared.payloadType());
    const kind = exprKindAt(stack, operand);
    if (kind == .type or kind == .function or kind == .type_function) return kind;
    if (inComptimeScope(operand.file, decl)) return .type_or_value;
    // In code that runs, a call gives a value. An `if` over a comptime-known optional type,
    // which the source does not mark as comptime, names it instead.
    return switch (operand.tag()) {
        .call, .call_comma, .call_one, .call_one_comma => .value,
        else => if (may_be_comptime) .type_or_value else .value,
    };
}

fn switchCaptureKind(stack: *Stack, file: *const File, decl: Decl) Kind {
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
        if (!holder.isUnion() or case.ast.values.len != 1) return .value;
        const value = case.ast.values[0];
        if (tree.nodeTag(value) != .enum_literal) return .value;
        const name = types.identifierName(tree, tree.nodeMainToken(value)) orelse return .value;
        return typeKindAt(stack, holder.fieldType(name) orelse return .value);
    }
    return .type_or_value;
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
