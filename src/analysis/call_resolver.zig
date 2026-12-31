const std = @import("std");
const import_resolver = @import("import_resolver.zig");
const type_exprs = @import("type_exprs.zig");
const TypeContext = @import("../type_context.zig").TypeContext;
const TypeInfo = @import("../types.zig").TypeInfo;

pub const CallInfo = struct {
    call_node: u32,
    method_name: []const u8,
    fqn: ?[]const u8,
    base_node: ?u32,
    param_count: usize,
};

pub fn isCallNode(tag: std.zig.Ast.Node.Tag) bool {
    return tag == .call or tag == .call_comma or tag == .call_one or tag == .call_one_comma;
}

pub fn resolveCall(
    tree: *const std.zig.Ast,
    call_node: u32,
    fqn_buffer: *[256]u8,
) ?CallInfo {
    const tags = tree.nodes.items(.tag);
    const datas = tree.nodes.items(.data);
    const token_tags = tree.tokens.items(.tag);

    if (call_node >= tags.len or !isCallNode(tags[call_node])) return null;

    var call_buf: [1]std.zig.Ast.Node.Index = undefined;
    const full_call = tree.fullCall(&call_buf, @enumFromInt(call_node)) orelse return null;
    const callee_node: u32 = @intFromEnum(full_call.ast.fn_expr);
    if (callee_node >= tags.len) return null;

    return switch (tags[callee_node]) {
        .identifier => blk: {
            const token = tree.nodes.items(.main_token)[callee_node];
            if (token >= token_tags.len or token_tags[token] != .identifier) return null;
            const name = tree.tokenSlice(token);
            break :blk .{
                .call_node = call_node,
                .method_name = name,
                .fqn = name,
                .base_node = null,
                .param_count = full_call.ast.params.len,
            };
        },
        .field_access => blk: {
            const field_access_data = datas[callee_node].node_and_token;
            const base_node = @intFromEnum(field_access_data[0]);
            const field_token = field_access_data[1];
            if (field_token >= token_tags.len or token_tags[field_token] != .identifier) return null;
            const field_name = tree.tokenSlice(field_token);
            const fqn = constructFqn(tree, base_node, field_name, fqn_buffer);
            break :blk .{
                .call_node = call_node,
                .method_name = field_name,
                .fqn = fqn,
                .base_node = base_node,
                .param_count = full_call.ast.params.len,
            };
        },
        else => null,
    };
}

pub fn callParam(tree: *const std.zig.Ast, call_node: u32, index: usize) ?u32 {
    const tags = tree.nodes.items(.tag);
    if (call_node >= tags.len or !isCallNode(tags[call_node])) return null;

    var call_buf: [1]std.zig.Ast.Node.Index = undefined;
    const full_call = tree.fullCall(&call_buf, @enumFromInt(call_node)) orelse return null;
    if (index >= full_call.ast.params.len) return null;
    return @intFromEnum(full_call.ast.params[index]);
}

pub fn constructFqn(
    tree: *const std.zig.Ast,
    base_node: u32,
    method_name: []const u8,
    buffer: *[256]u8,
) ?[]const u8 {
    const tags = tree.nodes.items(.tag);
    const datas = tree.nodes.items(.data);
    const main_tokens = tree.nodes.items(.main_token);
    const token_tags = tree.tokens.items(.tag);

    var parts: [16][]const u8 = undefined;
    var count: usize = 0;
    var node = base_node;

    while (true) {
        if (node >= tags.len) return null;

        switch (tags[node]) {
            .identifier => {
                const ident_token = main_tokens[node];
                if (ident_token >= token_tags.len or token_tags[ident_token] != .identifier) return null;
                if (count >= parts.len) return null;
                parts[count] = tree.tokenSlice(ident_token);
                count += 1;
                break;
            },
            .field_access => {
                const field_access = datas[node].node_and_token;
                const field_token = field_access[1];
                if (field_token >= token_tags.len or token_tags[field_token] != .identifier) return null;
                if (count >= parts.len) return null;
                parts[count] = tree.tokenSlice(field_token);
                count += 1;
                node = @intFromEnum(field_access[0]);
            },
            else => return null,
        }
    }

    var pos: usize = 0;
    var idx: usize = count;
    while (idx > 0) : (idx -= 1) {
        if (!appendFqnPart(buffer, parts[idx - 1], &pos)) return null;
        if (idx > 1 and !appendFqnSeparator(buffer, &pos)) return null;
    }

    if (!appendFqnSeparator(buffer, &pos)) return null;
    if (!appendFqnPart(buffer, method_name, &pos)) return null;

    return buffer[0..pos];
}

pub fn resolveResultLocationType(
    tree: *const std.zig.Ast,
    type_ctx: *TypeContext,
    parent_map: []const u32,
    expr_node: u32,
) ?TypeInfo {
    const tags = tree.nodes.items(.tag);
    const datas = tree.nodes.items(.data);

    var node = expr_node;
    var depth: u32 = 0;
    while (node < parent_map.len and depth < 64) : (depth += 1) {
        const parent = parent_map[node];
        if (parent == 0 or parent >= tags.len) break;

        switch (tags[parent]) {
            .grouped_expression, .unwrap_optional, .@"try", .@"catch", .if_simple, .@"if" => {
                node = parent;
                continue;
            },
            .builtin_call, .builtin_call_comma, .builtin_call_two, .builtin_call_two_comma => {
                if (type_exprs.builtinCallName(tree, parent)) |name| {
                    if (std.mem.eql(u8, name, "@as")) {
                        var buf: [2]std.zig.Ast.Node.Index = undefined;
                        const params = tree.builtinCallParams(&buf, @enumFromInt(parent)) orelse return null;
                        if (params.len < 2) return null;
                        const type_node = @intFromEnum(params[0]);
                        const value_node = @intFromEnum(params[1]);
                        if (!nodeIsAncestor(value_node, expr_node, parent_map)) return null;
                        if (type_ctx.getTypeFromAstNode(type_node)) |ti| return ti;
                        return typeInfoFromTypeNode(tree, tags, datas, type_node);
                    }
                }
                return null;
            },
            .simple_var_decl, .local_var_decl, .global_var_decl, .aligned_var_decl => {
                const full = tree.fullVarDecl(@enumFromInt(parent)) orelse return null;
                if (full.ast.type_node.unwrap()) |type_node| {
                    if (type_ctx.getTypeFromAstNode(@intFromEnum(type_node))) |ti| return ti;
                    if (typeInfoFromTypeNode(tree, tags, datas, @intFromEnum(type_node))) |ti| return ti;
                }
                if (full.ast.init_node.unwrap()) |init_node| {
                    if (nodeIsAncestor(@intFromEnum(init_node), expr_node, parent_map)) {
                        if (type_ctx.getExpressionTypeStrict(@intFromEnum(init_node))) |ti| {
                            if (!isUnknownTypeInfo(ti)) return ti;
                        }
                    }
                }
                return null;
            },
            .@"return" => {
                if (findAncestorFn(tags, parent_map, parent)) |fn_node| {
                    if (type_ctx.getContainingFunctionReturnType(fn_node)) |ti| {
                        if (!isUnknownTypeInfo(ti)) return ti;
                    }
                    if (returnTypeInfoFromFn(tree, tags, datas, fn_node)) |ti| return ti;
                }
                return null;
            },
            else => {
                if (isAssignTag(tags[parent])) {
                    const pair = datas[parent].node_and_node;
                    const lhs = @intFromEnum(pair[0]);
                    const rhs = @intFromEnum(pair[1]);
                    if (nodeIsAncestor(rhs, expr_node, parent_map)) {
                        if (type_ctx.getExpressionTypeStrict(lhs)) |ti| {
                            if (!isUnknownTypeInfo(ti)) return ti;
                        }
                    }
                }
                return null;
            },
        }
    }
    return null;
}

pub fn typeInfoFromTypeNode(
    tree: *const std.zig.Ast,
    tags: []const std.zig.Ast.Node.Tag,
    datas: []const std.zig.Ast.Node.Data,
    type_node: u32,
) ?TypeInfo {
    if (type_node >= tags.len) return null;
    return switch (tags[type_node]) {
        .error_union => {
            const pair = datas[type_node].node_and_node;
            return typeInfoFromTypeNode(tree, tags, datas, @intFromEnum(pair[1]));
        },
        .optional_type => {
            const child = datas[type_node].node;
            return typeInfoFromTypeNode(tree, tags, datas, @intFromEnum(child));
        },
        .ptr_type_sentinel, .ptr_type, .ptr_type_aligned, .ptr_type_bit_range => {
            if (tree.fullPtrType(@enumFromInt(type_node))) |pt| {
                const has_sentinel = pt.ast.sentinel != .none;
                return .{
                    .kind = if (pt.size == .slice) .slice else .pointer,
                    .sentinel = if (has_sentinel) .{ .value = 0 } else null,
                };
            }
            return TypeInfo.initPointer();
        },
        .slice_sentinel, .array_type_sentinel => TypeInfo{ .kind = .slice, .sentinel = .{ .value = 0 } },
        .slice, .slice_open => TypeInfo{ .kind = .slice },
        else => null,
    };
}

pub fn isAssignTag(tag: std.zig.Ast.Node.Tag) bool {
    return switch (tag) {
        .assign,
        .assign_mul,
        .assign_div,
        .assign_mod,
        .assign_add,
        .assign_sub,
        .assign_shl,
        .assign_shl_sat,
        .assign_shr,
        .assign_bit_and,
        .assign_bit_xor,
        .assign_bit_or,
        .assign_mul_wrap,
        .assign_add_wrap,
        .assign_sub_wrap,
        .assign_mul_sat,
        .assign_add_sat,
        .assign_sub_sat,
        => true,
        else => false,
    };
}

pub fn isContainerTag(tag: std.zig.Ast.Node.Tag) bool {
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
        => true,
        else => false,
    };
}

fn appendFqnPart(buffer: *[256]u8, part: []const u8, pos: *usize) bool {
    if (part.len == 0) return false;
    if (pos.* + part.len > buffer.len) return false;
    std.mem.copyForwards(u8, buffer[pos.* .. pos.* + part.len], part);
    pos.* += part.len;
    return true;
}

fn appendFqnSeparator(buffer: *[256]u8, pos: *usize) bool {
    if (pos.* >= buffer.len) return false;
    buffer[pos.*] = '.';
    pos.* += 1;
    return true;
}

fn isUnknownTypeInfo(info: TypeInfo) bool {
    return info.kind == .unknown and info.type_str == null and !info.hasSentinel();
}

fn findAncestorFn(tags: []const std.zig.Ast.Node.Tag, parent_map: []const u32, start_node: u32) ?u32 {
    var node = start_node;
    var depth: u32 = 0;
    while (node < parent_map.len and depth < 64) : (depth += 1) {
        const parent = parent_map[node];
        if (parent == 0 or parent >= tags.len) return null;
        if (tags[parent] == .fn_decl) return parent;
        node = parent;
    }
    return null;
}

fn returnTypeInfoFromFn(
    tree: *const std.zig.Ast,
    tags: []const std.zig.Ast.Node.Tag,
    datas: []const std.zig.Ast.Node.Data,
    fn_node: u32,
) ?TypeInfo {
    if (fn_node >= tags.len or tags[fn_node] != .fn_decl) return null;
    var buf: [1]std.zig.Ast.Node.Index = undefined;
    const fn_proto = tree.fullFnProto(&buf, @enumFromInt(fn_node)) orelse return null;
    const ret_type_node = @intFromEnum(fn_proto.ast.return_type);
    return typeInfoFromTypeNode(tree, tags, datas, ret_type_node);
}

/// The literal in an initializer that names a member of the result location type, such as
/// `.init` in `const list: List = try .init(allocator);` and `.empty` in `= .empty;`.
pub fn resultLiteral(tree: *const std.zig.Ast, initializer: usize) ?u32 {
    const tags = tree.nodes.items(.tag);
    var node = withoutValueWrappers(tree, initializer) orelse return null;
    while (tags[node] == .@"catch") {
        node = withoutValueWrappers(tree, @intFromEnum(tree.nodes.items(.data)[node].node_and_node[0])) orelse return null;
    }
    var buffer: [1]std.zig.Ast.Node.Index = undefined;
    const literal = if (tree.fullCall(&buffer, @enumFromInt(node))) |call| @intFromEnum(call.ast.fn_expr) else node;
    return if (tags[literal] == .enum_literal) @intCast(literal) else null;
}

/// The expression inside any `try`, `&`, `.*`, `?`, `.?` and parentheses around it. A loop,
/// because such a chain can be as long as the file.
fn withoutValueWrappers(tree: *const std.zig.Ast, expr: usize) ?usize {
    const tags = tree.nodes.items(.tag);
    const datas = tree.nodes.items(.data);
    var node = expr;
    while (node < tags.len) {
        node = switch (tags[node]) {
            .@"try", .address_of, .deref, .optional_type => @intFromEnum(datas[node].node),
            .grouped_expression, .unwrap_optional => @intFromEnum(datas[node].node_and_token[0]),
            else => return node,
        };
    }
    return null;
}

fn isRootDeclNode(tree: *const std.zig.Ast, node_index: usize) bool {
    for (tree.rootDecls()) |decl| {
        if (@intFromEnum(decl) == node_index) return true;
    }
    return false;
}

fn isThisBuiltinCall(tree: *const std.zig.Ast, node: usize) bool {
    const main_tokens = tree.nodes.items(.main_token);
    if (node >= main_tokens.len) return false;
    const token = main_tokens[node];
    if (token >= tree.tokens.len) return false;
    return std.mem.eql(u8, tree.tokenSlice(token), "@This");
}

fn nodeIsAncestor(ancestor: u32, descendant: u32, parent_map: []const u32) bool {
    if (ancestor == descendant) return true;
    var node = descendant;
    var depth: u32 = 0;
    while (node < parent_map.len and depth < 256) : (depth += 1) {
        const parent = parent_map[node];
        if (parent == 0 or parent >= parent_map.len) return false;
        if (parent == ancestor) return true;
        node = parent;
    }
    return false;
}
