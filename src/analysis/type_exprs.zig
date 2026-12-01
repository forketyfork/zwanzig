//! Syntactic checks for expressions whose value is a type. They rely on the language itself
//! (type-constructor syntax, Zig's TitleCase type-returning builtins, the type-valued fields of
//! `std.builtin.Type`), not on how user code names its declarations.

const std = @import("std");
const compat = @import("../compat.zig");
const Ast = std.zig.Ast;

/// Container, union and error-set declarations.
pub fn isTypeDefinitionTag(tag: Ast.Node.Tag) bool {
    return switch (tag) {
        .container_decl,
        .container_decl_trailing,
        .container_decl_two,
        .container_decl_two_trailing,
        .container_decl_arg,
        .container_decl_arg_trailing,
        .tagged_union,
        .tagged_union_trailing,
        .tagged_union_enum_tag,
        .tagged_union_enum_tag_trailing,
        .tagged_union_two,
        .tagged_union_two_trailing,
        .error_set_decl,
        => true,
        else => false,
    };
}

pub fn isFunctionTypeTag(tag: Ast.Node.Tag) bool {
    return switch (tag) {
        .fn_proto,
        .fn_proto_simple,
        .fn_proto_one,
        .fn_proto_multi,
        => true,
        else => false,
    };
}

/// Pointer, array, optional, error-union and anyframe type expressions.
pub fn isTypeConstructorTag(tag: Ast.Node.Tag) bool {
    return switch (tag) {
        .merge_error_sets,
        .error_union,
        .optional_type,
        .anyframe_type,
        .ptr_type,
        .ptr_type_sentinel,
        .ptr_type_bit_range,
        .ptr_type_aligned,
        .array_type,
        .array_type_sentinel,
        => true,
        else => false,
    };
}

pub fn builtinCallName(tree: *const Ast, node: usize) ?[]const u8 {
    switch (tree.nodes.items(.tag)[node]) {
        .builtin_call, .builtin_call_comma, .builtin_call_two, .builtin_call_two_comma => {},
        else => return null,
    }
    const builtin_token = tree.nodes.items(.main_token)[node];
    if (tree.tokens.items(.tag)[builtin_token] != .builtin) return null;
    return tree.tokenSlice(builtin_token);
}

/// Zig names its type-returning builtins in TitleCase (`@TypeOf`, `@FieldType`, `@Int`,
/// `@Struct`, ...), and only those.
pub fn isTypeFactoryBuiltin(name: []const u8) bool {
    return name.len > 1 and name[0] == '@' and std.ascii.isUpper(name[1]);
}

pub fn isCompileErrorExpr(tree: *const Ast, node: usize) bool {
    switch (tree.nodes.items(.tag)[node]) {
        .unwrap_optional, .grouped_expression => {
            return isCompileErrorExpr(tree, @intFromEnum(tree.nodes.items(.data)[node].node_and_token[0]));
        },
        else => {},
    }
    const name = builtinCallName(tree, node) orelse return false;
    return std.mem.eql(u8, name, "@compileError");
}

/// Fields of `std.builtin.Type` and its nested structs whose value is a type.
pub fn isTypeInfoTypeField(name: []const u8) bool {
    const names = [_][]const u8{ "child", "type", "return_type", "payload", "error_set", "tag_type", "backing_integer" };
    for (names) |candidate| {
        if (std.mem.eql(u8, name, candidate)) return true;
    }
    return false;
}

/// `@typeInfo(T)`, or reflection metadata reached from it (`@typeInfo(T).@"struct".fields[0]`).
pub fn isTypeInfoBaseExpr(tree: *const Ast, node: usize) bool {
    const datas = tree.nodes.items(.data);
    switch (tree.nodes.items(.tag)[node]) {
        .builtin_call, .builtin_call_comma, .builtin_call_two, .builtin_call_two_comma => {
            const name = builtinCallName(tree, node) orelse return false;
            return std.mem.eql(u8, name, "@typeInfo");
        },
        .field_access => {
            const base, const field_token = datas[node].node_and_token;
            // Past a type-valued field (`@typeInfo(T).pointer.child`), members are looked up on
            // that type, not on reflection metadata.
            if (isTypeValuedField(tree, @intFromEnum(base), field_token)) return false;
            return isTypeInfoBaseExpr(tree, @intFromEnum(base));
        },
        .array_access => return isTypeInfoBaseExpr(tree, @intFromEnum(datas[node].node_and_node[0])),
        .unwrap_optional, .grouped_expression => return isTypeInfoBaseExpr(tree, @intFromEnum(datas[node].node_and_token[0])),
        else => return false,
    }
}

/// A type-valued field of reflection metadata, such as `@typeInfo(T).pointer.child`.
pub fn isTypeInfoDerivedExpr(tree: *const Ast, node: usize) bool {
    const datas = tree.nodes.items(.data);
    switch (tree.nodes.items(.tag)[node]) {
        .field_access => {
            const base, const field_token = datas[node].node_and_token;
            return isTypeValuedField(tree, @intFromEnum(base), field_token) and isTypeInfoBaseExpr(tree, @intFromEnum(base));
        },
        .unwrap_optional, .grouped_expression => return isTypeInfoDerivedExpr(tree, @intFromEnum(datas[node].node_and_token[0])),
        else => return false,
    }
}

/// Matches `info.child` in `switch (@typeInfo(T)) { .pointer => |info| info.child, ... }`, where
/// `payload_token` is the capture of the prong.
pub fn isTypeInfoPayloadField(tree: *const Ast, payload_token: ?Ast.TokenIndex, node: usize) bool {
    const token_tags = tree.tokens.items(.tag);
    const datas = tree.nodes.items(.data);
    var payload = payload_token orelse return false;
    if (token_tags[payload] == .asterisk) payload += 1;
    if (token_tags[payload] != .identifier) return false;

    switch (tree.nodes.items(.tag)[node]) {
        .unwrap_optional, .grouped_expression => return isTypeInfoPayloadField(tree, payload, @intFromEnum(datas[node].node_and_token[0])),
        .field_access => {},
        else => return false,
    }
    const base, const field_token = datas[node].node_and_token;
    if (!isTypeInfoTypeFieldToken(tree, field_token)) return false;
    if (tree.nodes.items(.tag)[@intFromEnum(base)] != .identifier) return false;
    const base_token = tree.nodes.items(.main_token)[@intFromEnum(base)];
    return std.mem.eql(u8, tree.tokenSlice(base_token), tree.tokenSlice(payload));
}

/// `field_token` names a type-valued field of the metadata `base`. Directly on `@typeInfo(T)`, a
/// name is a tag of `std.builtin.Type` instead: `@typeInfo(E).error_set` is the list of errors,
/// and `@typeInfo(T).type` is void.
fn isTypeValuedField(tree: *const Ast, base: usize, field_token: Ast.TokenIndex) bool {
    return isTypeInfoTypeFieldToken(tree, field_token) and !isTypeInfoCall(tree, base);
}

fn isTypeInfoCall(tree: *const Ast, node: usize) bool {
    if (tree.nodes.items(.tag)[node] == .grouped_expression) {
        return isTypeInfoCall(tree, @intFromEnum(tree.nodes.items(.data)[node].node_and_token[0]));
    }
    const name = builtinCallName(tree, node) orelse return false;
    return std.mem.eql(u8, name, "@typeInfo");
}

fn isTypeInfoTypeFieldToken(tree: *const Ast, token: Ast.TokenIndex) bool {
    return tree.tokens.items(.tag)[token] == .identifier and isTypeInfoTypeField(tree.tokenSlice(token));
}

fn parseExpr(allocator: std.mem.Allocator, comptime decl: []const u8) !Ast {
    return compat.parseAst(allocator, "const x = " ++ decl ++ ";");
}

fn initNode(tree: *const Ast) !usize {
    const decl = tree.fullVarDecl(tree.rootDecls()[0]) orelse return error.TestUnexpectedResult;
    const init_node = decl.ast.init_node.unwrap() orelse return error.TestUnexpectedResult;
    return @intFromEnum(init_node);
}

test "a type-valued field of reflection metadata is derived from @typeInfo, a tag of it is not" {
    const cases = [_]struct { source: []const u8, derived: bool }{
        .{ .source = "@typeInfo(T).pointer.child", .derived = true },
        .{ .source = "@typeInfo(T).@\"struct\".fields[0].type", .derived = true },
        .{ .source = "@typeInfo(T).optional.child", .derived = true },
        .{ .source = "@typeInfo(T).pointer.child.child", .derived = false },
        .{ .source = "@typeInfo(T).pointer.size", .derived = false },
        .{ .source = "value.child", .derived = false },
        .{ .source = "@typeInfo(F).@\"fn\".return_type.?", .derived = true },
        .{ .source = "@typeInfo(T).error_union.error_set", .derived = true },
        .{ .source = "@typeInfo(E).error_set", .derived = false },
        .{ .source = "@typeInfo(E).error_set.?", .derived = false },
        .{ .source = "(@typeInfo(T)).type", .derived = false },
    };
    inline for (cases) |case| {
        var tree = try parseExpr(std.testing.allocator, case.source);
        defer tree.deinit(std.testing.allocator);
        try std.testing.expectEqual(case.derived, isTypeInfoDerivedExpr(&tree, try initNode(&tree)));
    }
}

test "only TitleCase builtins return types" {
    try std.testing.expect(isTypeFactoryBuiltin("@TypeOf"));
    try std.testing.expect(isTypeFactoryBuiltin("@FieldType"));
    try std.testing.expect(!isTypeFactoryBuiltin("@typeInfo"));
    try std.testing.expect(!isTypeFactoryBuiltin("@"));
}
