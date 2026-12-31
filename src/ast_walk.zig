const std = @import("std");
const compat = @import("compat.zig");

const Ast = std.zig.Ast;
const log = std.log.scoped(.ast_walk);

/// Maximum number of block statements to process. Blocks exceeding this limit
/// will have guard detection truncated with a warning.
pub const max_block_statements = 64;

pub fn walk(
    comptime Visitor: type,
    tree: *const Ast,
    node: u32,
    visitor: *Visitor,
) @typeInfo(@TypeOf(Visitor.visit)).@"fn".return_type.? {
    const WalkError = @typeInfo(@TypeOf(Visitor.visit)).@"fn".return_type.?;

    if (visitor.stop) return;
    if (node == 0) return;

    const tags = tree.nodes.items(.tag);
    if (node >= tags.len) return;

    try visitor.visit(tree, node, tags[node]);
    if (visitor.stop) return;

    if (tree.fullSwitchCase(@enumFromInt(node))) |full_case| {
        for (full_case.ast.values) |value| {
            try walk(Visitor, tree, @intFromEnum(value), visitor);
            if (visitor.stop) return;
        }
        try walk(Visitor, tree, @intFromEnum(full_case.ast.target_expr), visitor);
        return;
    }

    const child = struct {
        fn visitChild(inner_tree: *const Ast, child_node: u32, inner_visitor: *Visitor) WalkError {
            return walk(Visitor, inner_tree, child_node, inner_visitor);
        }
    };

    try walkChildren(Visitor, tree, node, visitor, child.visitChild);
}

pub fn walkChildren(
    comptime Visitor: type,
    tree: *const Ast,
    node: u32,
    visitor: *Visitor,
    comptime child_fn: anytype,
) @typeInfo(@TypeOf(child_fn)).@"fn".return_type.? {
    if (node == 0) return;

    const tags = tree.nodes.items(.tag);
    if (node >= tags.len) return;

    if (tree.fullSwitchCase(@enumFromInt(node))) |full_case| {
        for (full_case.ast.values) |value| {
            try child_fn(tree, @intFromEnum(value), visitor);
            if (shouldStop(Visitor, visitor)) return;
        }
        try child_fn(tree, @intFromEnum(full_case.ast.target_expr), visitor);
        return;
    }

    const datas = tree.nodes.items(.data);

    switch (tags[node]) {
        .block, .block_semicolon => {
            const extra_range = datas[node].extra_range;
            const start = @intFromEnum(extra_range.start);
            const end = @intFromEnum(extra_range.end);
            const statements = tree.extra_data[start..end];
            for (statements) |stmt| {
                try child_fn(tree, stmt, visitor);
                if (shouldStop(Visitor, visitor)) return;
            }
            return;
        },
        .block_two, .block_two_semicolon => {
            const pair = datas[node].opt_node_and_opt_node;
            if (pair[0].unwrap()) |n| {
                try child_fn(tree, @intFromEnum(n), visitor);
                if (shouldStop(Visitor, visitor)) return;
            }
            if (pair[1].unwrap()) |n| {
                try child_fn(tree, @intFromEnum(n), visitor);
            }
            return;
        },
        .fn_decl => {
            const body = @intFromEnum(datas[node].node_and_node[1]);
            if (body != 0) {
                try child_fn(tree, body, visitor);
            }
            return;
        },
        .test_decl => {
            const body = @intFromEnum(datas[node].opt_token_and_node[1]);
            if (body != 0) {
                try child_fn(tree, body, visitor);
            }
            return;
        },
        .simple_var_decl, .local_var_decl, .global_var_decl, .aligned_var_decl => {
            const full = tree.fullVarDecl(@enumFromInt(node)) orelse return;
            if (full.ast.type_node.unwrap()) |type_node| {
                try child_fn(tree, @intFromEnum(type_node), visitor);
                if (shouldStop(Visitor, visitor)) return;
            }
            if (full.ast.init_node.unwrap()) |init| {
                try child_fn(tree, @intFromEnum(init), visitor);
            }
            return;
        },
        .container_field_init, .container_field_align, .container_field => {
            const full = tree.fullContainerField(@enumFromInt(node)) orelse return;
            inline for (.{ full.ast.type_expr, full.ast.align_expr, full.ast.value_expr }) |maybe_child| {
                if (maybe_child.unwrap()) |child| {
                    try child_fn(tree, @intFromEnum(child), visitor);
                    if (shouldStop(Visitor, visitor)) return;
                }
            }
            return;
        },
        .assign_destructure => {
            const full = tree.assignDestructure(@enumFromInt(node));
            // The value is evaluated before the variables come into scope.
            try child_fn(tree, @intFromEnum(full.ast.value_expr), visitor);
            if (shouldStop(Visitor, visitor)) return;
            for (full.ast.variables) |variable| {
                try child_fn(tree, @intFromEnum(variable), visitor);
                if (shouldStop(Visitor, visitor)) return;
            }
            return;
        },
        .@"if", .if_simple => {
            const full = tree.fullIf(@enumFromInt(node)) orelse return;
            try child_fn(tree, @intFromEnum(full.ast.cond_expr), visitor);
            if (shouldStop(Visitor, visitor)) return;
            try child_fn(tree, @intFromEnum(full.ast.then_expr), visitor);
            if (shouldStop(Visitor, visitor)) return;
            if (full.ast.else_expr.unwrap()) |else_node| {
                try child_fn(tree, @intFromEnum(else_node), visitor);
            }
            return;
        },
        .@"while", .while_simple, .while_cont => {
            const full = tree.fullWhile(@enumFromInt(node)) orelse return;
            try child_fn(tree, @intFromEnum(full.ast.cond_expr), visitor);
            if (shouldStop(Visitor, visitor)) return;
            try child_fn(tree, @intFromEnum(full.ast.then_expr), visitor);
            if (shouldStop(Visitor, visitor)) return;
            if (full.ast.else_expr.unwrap()) |else_node| {
                try child_fn(tree, @intFromEnum(else_node), visitor);
                if (shouldStop(Visitor, visitor)) return;
            }
            if (full.ast.cont_expr.unwrap()) |cont| {
                try child_fn(tree, @intFromEnum(cont), visitor);
            }
            return;
        },
        .@"for", .for_simple => {
            const full = tree.fullFor(@enumFromInt(node)) orelse return;
            for (full.ast.inputs) |input| {
                try child_fn(tree, @intFromEnum(input), visitor);
                if (shouldStop(Visitor, visitor)) return;
            }
            try child_fn(tree, @intFromEnum(full.ast.then_expr), visitor);
            if (shouldStop(Visitor, visitor)) return;
            if (full.ast.else_expr.unwrap()) |else_node| {
                try child_fn(tree, @intFromEnum(else_node), visitor);
            }
            return;
        },
        .call, .call_comma, .call_one, .call_one_comma => {
            var buf: [1]Ast.Node.Index = undefined;
            const full = tree.fullCall(&buf, @enumFromInt(node)) orelse return;
            try child_fn(tree, @intFromEnum(full.ast.fn_expr), visitor);
            if (shouldStop(Visitor, visitor)) return;
            for (full.ast.params) |param| {
                try child_fn(tree, @intFromEnum(param), visitor);
                if (shouldStop(Visitor, visitor)) return;
            }
            return;
        },
        .builtin_call, .builtin_call_comma, .builtin_call_two, .builtin_call_two_comma => {
            var buf: [2]Ast.Node.Index = undefined;
            const params = tree.builtinCallParams(&buf, @enumFromInt(node)) orelse return;
            for (params) |param| {
                try child_fn(tree, @intFromEnum(param), visitor);
                if (shouldStop(Visitor, visitor)) return;
            }
            return;
        },
        .struct_init,
        .struct_init_comma,
        .struct_init_one,
        .struct_init_one_comma,
        .struct_init_dot,
        .struct_init_dot_comma,
        .struct_init_dot_two,
        .struct_init_dot_two_comma,
        => {
            var buf: [2]Ast.Node.Index = undefined;
            const struct_init = tree.fullStructInit(&buf, @enumFromInt(node)) orelse return;
            if (struct_init.ast.type_expr.unwrap()) |type_node| {
                try child_fn(tree, @intFromEnum(type_node), visitor);
                if (shouldStop(Visitor, visitor)) return;
            }
            for (struct_init.ast.fields) |field| {
                try child_fn(tree, @intFromEnum(field), visitor);
                if (shouldStop(Visitor, visitor)) return;
            }
            return;
        },
        .array_init,
        .array_init_comma,
        .array_init_one,
        .array_init_one_comma,
        .array_init_dot,
        .array_init_dot_comma,
        .array_init_dot_two,
        .array_init_dot_two_comma,
        => {
            var buf: [2]Ast.Node.Index = undefined;
            const array_init = tree.fullArrayInit(&buf, @enumFromInt(node)) orelse return;
            if (array_init.ast.type_expr.unwrap()) |type_node| {
                try child_fn(tree, @intFromEnum(type_node), visitor);
                if (shouldStop(Visitor, visitor)) return;
            }
            for (array_init.ast.elements) |elem| {
                try child_fn(tree, @intFromEnum(elem), visitor);
                if (shouldStop(Visitor, visitor)) return;
            }
            return;
        },
        .@"switch", .switch_comma => {
            const full = tree.switchFull(@enumFromInt(node));
            try child_fn(tree, @intFromEnum(full.ast.condition), visitor);
            if (shouldStop(Visitor, visitor)) return;
            for (full.ast.cases) |case_node| {
                try child_fn(tree, @intFromEnum(case_node), visitor);
                if (shouldStop(Visitor, visitor)) return;
            }
            return;
        },
        .@"return" => {
            if (datas[node].opt_node.unwrap()) |ret_node| {
                try child_fn(tree, @intFromEnum(ret_node), visitor);
            }
            return;
        },
        .@"break", .@"continue" => {
            if (datas[node].opt_token_and_opt_node[1].unwrap()) |break_node| {
                try child_fn(tree, @intFromEnum(break_node), visitor);
            }
            return;
        },
        .@"errdefer" => {
            const body = @intFromEnum(compat.errdeferData(datas[node]).body_node);
            if (body != 0) {
                try child_fn(tree, body, visitor);
            }
            return;
        },
        .for_range => {
            const pair = datas[node].node_and_opt_node;
            try child_fn(tree, @intFromEnum(pair[0]), visitor);
            if (shouldStop(Visitor, visitor)) return;
            if (pair[1].unwrap()) |end_node| {
                try child_fn(tree, @intFromEnum(end_node), visitor);
            }
            return;
        },
        .anyframe_type => {
            try child_fn(tree, @intFromEnum(datas[node].token_and_node[1]), visitor);
            return;
        },
        .ptr_type, .ptr_type_aligned, .ptr_type_sentinel, .ptr_type_bit_range => {
            const ptr_info = tree.fullPtrType(@enumFromInt(node)) orelse return;
            inline for (.{
                ptr_info.ast.sentinel,
                ptr_info.ast.align_node,
                ptr_info.ast.bit_range_start,
                ptr_info.ast.bit_range_end,
                ptr_info.ast.addrspace_node,
            }) |maybe_child| {
                if (maybe_child.unwrap()) |child| {
                    try child_fn(tree, @intFromEnum(child), visitor);
                    if (shouldStop(Visitor, visitor)) return;
                }
            }
            try child_fn(tree, @intFromEnum(ptr_info.ast.child_type), visitor);
            return;
        },
        .array_type, .array_type_sentinel => {
            const arr_type = tree.fullArrayType(@enumFromInt(node)) orelse return;
            const elem_count = @intFromEnum(arr_type.ast.elem_count);
            if (elem_count != 0) {
                try child_fn(tree, elem_count, visitor);
                if (shouldStop(Visitor, visitor)) return;
            }
            if (arr_type.ast.sentinel.unwrap()) |sentinel| {
                try child_fn(tree, @intFromEnum(sentinel), visitor);
                if (shouldStop(Visitor, visitor)) return;
            }
            const elem_type = @intFromEnum(arr_type.ast.elem_type);
            if (elem_type != 0) {
                try child_fn(tree, elem_type, visitor);
            }
            return;
        },
        .slice, .slice_open, .slice_sentinel => {
            const slice = tree.fullSlice(@enumFromInt(node)) orelse return;
            const sliced = @intFromEnum(slice.ast.sliced);
            if (sliced != 0) {
                try child_fn(tree, sliced, visitor);
                if (shouldStop(Visitor, visitor)) return;
            }
            const start = @intFromEnum(slice.ast.start);
            if (start != 0) {
                try child_fn(tree, start, visitor);
                if (shouldStop(Visitor, visitor)) return;
            }
            if (slice.ast.end.unwrap()) |end_node| {
                try child_fn(tree, @intFromEnum(end_node), visitor);
                if (shouldStop(Visitor, visitor)) return;
            }
            if (slice.ast.sentinel.unwrap()) |sentinel_node| {
                try child_fn(tree, @intFromEnum(sentinel_node), visitor);
            }
            return;
        },
        .optional_type,
        .bool_not,
        .negation,
        .bit_not,
        .negation_wrap,
        .address_of,
        .@"try",
        .deref,
        .@"defer",
        .@"comptime",
        .@"nosuspend",
        .@"suspend",
        .@"resume",
        => {
            const child = @intFromEnum(datas[node].node);
            if (child != 0) {
                try child_fn(tree, child, visitor);
            }
            return;
        },
        .unwrap_optional, .grouped_expression, .field_access, .asm_input, .asm_simple => {
            const child = @intFromEnum(datas[node].node_and_token[0]);
            if (child != 0) {
                try child_fn(tree, child, visitor);
            }
            return;
        },
        .bool_and,
        .bool_or,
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
        .bang_equal,
        .equal_equal,
        .less_than,
        .greater_than,
        .less_or_equal,
        .greater_or_equal,
        .merge_error_sets,
        .mul,
        .div,
        .mod,
        .mul_wrap,
        .mul_sat,
        .add,
        .sub,
        .array_cat,
        .add_wrap,
        .sub_wrap,
        .add_sat,
        .sub_sat,
        .shl,
        .shl_sat,
        .shr,
        .bit_and,
        .bit_xor,
        .bit_or,
        .@"orelse",
        .@"catch",
        .error_union,
        .array_access,
        .switch_range,
        => {
            const pair = datas[node].node_and_node;
            const lhs = @intFromEnum(pair[0]);
            const rhs = @intFromEnum(pair[1]);
            if (lhs != 0) {
                try child_fn(tree, lhs, visitor);
                if (shouldStop(Visitor, visitor)) return;
            }
            if (rhs != 0) {
                try child_fn(tree, rhs, visitor);
            }
            return;
        },
        else => {
            if (compat.isArrayMultTag(tags[node])) {
                const pair = datas[node].node_and_node;
                const lhs = @intFromEnum(pair[0]);
                const rhs = @intFromEnum(pair[1]);
                if (lhs != 0) {
                    try child_fn(tree, lhs, visitor);
                    if (shouldStop(Visitor, visitor)) return;
                }
                if (rhs != 0) {
                    try child_fn(tree, rhs, visitor);
                }
                return;
            }
        },
    }
}

fn shouldStop(comptime Visitor: type, visitor: *Visitor) bool {
    if (@hasField(Visitor, "stop")) {
        return visitor.stop;
    }
    return false;
}

/// Records the parent of every node below `root`, following each child edge that `walkChildren`
/// knows about. The first parent recorded for a node wins; `0` means "no parent".
/// It does not enter container declarations, so a scan of one function stays inside that function.
pub fn fillParentMap(tree: *const Ast, root: u32, parent_map: []u32) void {
    const tags = tree.nodes.items(.tag);
    if (root == 0 or root >= tags.len) return;
    fillParentMapInternal(tree, root, 0, parent_map);
}

/// The parent map of the whole tree. Every function, test, `comptime` block, container field and variable declaration is a root, so
/// declarations nested in function bodies and containers are covered, and the members of every
/// container are linked to it. The types and other expressions of a function signature are linked
/// to its prototype, the alignment of a variable to its declaration, and the argument of a container
/// (`enum(T)`) to the container.
pub fn buildParentMap(allocator: std.mem.Allocator, tree: *const Ast) std.mem.Allocator.Error![]u32 {
    const tags = tree.nodes.items(.tag);
    const parent_map = try allocator.alloc(u32, tags.len);
    @memset(parent_map, 0);
    for (tags, 0..) |tag, i| {
        switch (tag) {
            .fn_decl,
            .test_decl,
            .@"comptime",
            .container_field_init,
            .container_field_align,
            .container_field,
            .simple_var_decl,
            .local_var_decl,
            .global_var_decl,
            .aligned_var_decl,
            => fillParentMap(tree, @intCast(i), parent_map),
            .fn_proto, .fn_proto_multi, .fn_proto_one, .fn_proto_simple => fillSignatureParents(tree, @intCast(i), parent_map),
            else => {},
        }
    }
    for (0..tags.len) |i| {
        if (tree.fullVarDecl(@enumFromInt(i))) |full| {
            for ([_]Ast.Node.OptionalIndex{ full.ast.align_node, full.ast.addrspace_node, full.ast.section_node }) |part| {
                const node = part.unwrap() orelse continue;
                fillParentMapInternal(tree, @intFromEnum(node), @intCast(i), parent_map);
            }
            continue;
        }
        var buffer: [2]Ast.Node.Index = undefined;
        const container = tree.fullContainerDecl(&buffer, @enumFromInt(i)) orelse continue;
        if (container.ast.arg.unwrap()) |arg| fillParentMapInternal(tree, @intFromEnum(arg), @intCast(i), parent_map);
        for (container.ast.members) |member| {
            const member_node = @intFromEnum(member);
            if (parent_map[member_node] == 0) parent_map[member_node] = @intCast(i);
        }
    }
    return parent_map;
}

fn fillSignatureParents(tree: *const Ast, proto_node: u32, parent_map: []u32) void {
    var buffer: [1]Ast.Node.Index = undefined;
    const proto = tree.fullFnProto(&buffer, @enumFromInt(proto_node)) orelse return;
    for (proto.ast.params) |param_type| fillParentMapInternal(tree, @intFromEnum(param_type), proto_node, parent_map);
    for ([_]Ast.Node.OptionalIndex{
        proto.ast.return_type,
        proto.ast.align_expr,
        proto.ast.addrspace_expr,
        proto.ast.section_expr,
        proto.ast.callconv_expr,
    }) |part| {
        const node = part.unwrap() orelse continue;
        fillParentMapInternal(tree, @intFromEnum(node), proto_node, parent_map);
    }
}

const ParentFiller = struct {
    parent_map: []u32,
    parent: u32,

    fn visitChild(tree: *const Ast, child: u32, filler: *ParentFiller) error{}!void {
        fillParentMapInternal(tree, child, filler.parent, filler.parent_map);
    }
};

fn fillParentMapInternal(tree: *const Ast, node: u32, parent: u32, parent_map: []u32) void {
    if (node == 0 or node >= parent_map.len) return;
    if (parent != 0 and parent_map[node] == 0) {
        parent_map[node] = parent;
    }
    var filler: ParentFiller = .{ .parent_map = parent_map, .parent = node };
    walkChildren(ParentFiller, tree, node, &filler, ParentFiller.visitChild) catch |err| switch (err) {};
}

pub fn isBlockTag(tag: Ast.Node.Tag) bool {
    return switch (tag) {
        .block, .block_semicolon, .block_two, .block_two_semicolon => true,
        else => false,
    };
}

/// Extract statements from a block node into a buffer.
/// Returns the number of statements, or null if the node is not a block.
pub fn getBlockStatements(
    tree: *const Ast,
    block: u32,
    stmts_buf: *[max_block_statements]u32,
) ?usize {
    const tags = tree.nodes.items(.tag);
    const datas = tree.nodes.items(.data);

    if (block >= tags.len) return null;

    var stmt_count: usize = 0;

    switch (tags[block]) {
        .block, .block_semicolon => {
            const extra = datas[block].extra_range;
            const start: usize = @intFromEnum(extra.start);
            const end: usize = @intFromEnum(extra.end);
            const total_stmts = end - start;
            if (total_stmts > max_block_statements) {
                log.warn("block has {d} statements, exceeding limit of {d}; processing may be incomplete", .{ total_stmts, max_block_statements });
            }
            const len = @min(total_stmts, max_block_statements);
            for (0..len) |i| {
                stmts_buf[i] = tree.extra_data[start + i];
                stmt_count += 1;
            }
        },
        .block_two, .block_two_semicolon => {
            const opt_nodes = datas[block].opt_node_and_opt_node;
            if (opt_nodes[0].unwrap()) |n| {
                stmts_buf[stmt_count] = @intFromEnum(n);
                stmt_count += 1;
            }
            if (opt_nodes[1].unwrap()) |n| {
                stmts_buf[stmt_count] = @intFromEnum(n);
                stmt_count += 1;
            }
        },
        else => return null,
    }

    return stmt_count;
}

/// Check if ancestor_node is an ancestor of descendant_node using a parent map.
/// The parent map should be populated via `fillParentMap`.
pub fn isAncestor(ancestor_node: u32, descendant_node: u32, parent_map: []const u32) bool {
    if (ancestor_node == descendant_node) return true;

    var node = descendant_node;
    var depth: u32 = 0;
    while (node < parent_map.len and depth < 64) : (depth += 1) {
        const parent = parent_map[node];
        if (parent == 0) break;
        if (parent == ancestor_node) return true;
        node = parent;
    }
    return false;
}

/// True when `node` sits inside the operand of `@TypeOf`, which the compiler does not evaluate.
pub fn isInsideTypeOfOperand(tree: *const Ast, node: u32, parent_map: []const u32) bool {
    const tags = tree.nodes.items(.tag);
    const main_tokens = tree.nodes.items(.main_token);

    var current = node;
    var depth: usize = 0;
    while (current < parent_map.len and depth < parent_map.len) : (depth += 1) {
        const parent = parent_map[current];
        if (parent == 0) return false;
        switch (tags[parent]) {
            .builtin_call, .builtin_call_comma, .builtin_call_two, .builtin_call_two_comma => {
                if (std.mem.eql(u8, tree.tokenSlice(main_tokens[parent]), "@TypeOf")) return true;
            },
            else => {},
        }
        current = parent;
    }
    return false;
}

test "fillParentMap records the children of plain and sentinel-terminated array types" {
    const allocator = std.testing.allocator;
    const source: [:0]const u8 =
        \\fn f() void {
        \\    _ = [3]u16;
        \\    _ = [4:0]u8;
        \\}
    ;
    var tree = try compat.parseAst(allocator, source);
    defer tree.deinit(allocator);

    const parent_map = try allocator.alloc(u32, tree.nodes.len);
    defer allocator.free(parent_map);
    @memset(parent_map, 0);
    fillParentMap(&tree, @intFromEnum(tree.rootDecls()[0]), parent_map);

    var checked: usize = 0;
    for (tree.nodes.items(.tag), 0..) |tag, index| {
        if (tag != .array_type and tag != .array_type_sentinel) continue;
        const node: u32 = @intCast(index);
        const arr_type = tree.fullArrayType(@enumFromInt(node)) orelse return error.TestExpectedArrayType;
        try std.testing.expectEqual(node, parent_map[@intFromEnum(arr_type.ast.elem_count)]);
        try std.testing.expectEqual(node, parent_map[@intFromEnum(arr_type.ast.elem_type)]);
        if (arr_type.ast.sentinel.unwrap()) |sentinel| {
            try std.testing.expectEqual(node, parent_map[@intFromEnum(sentinel)]);
            try std.testing.expectEqual(Ast.Node.Tag.array_type_sentinel, tag);
        }
        checked += 1;
    }
    try std.testing.expectEqual(@as(usize, 2), checked);
}

test "fillParentMap records the sentinel, alignment and bit range of pointer types" {
    const allocator = std.testing.allocator;
    const source: [:0]const u8 =
        \\fn f() void {
        \\    _ = [*:sentinel]u8;
        \\    _ = *align(alignment) u8;
        \\    _ = *align(alignment:offset:size) u8;
        \\}
    ;
    var tree = try compat.parseAst(allocator, source);
    defer tree.deinit(allocator);

    const parent_map = try allocator.alloc(u32, tree.nodes.len);
    defer allocator.free(parent_map);
    @memset(parent_map, 0);
    fillParentMap(&tree, @intFromEnum(tree.rootDecls()[0]), parent_map);

    var checked: usize = 0;
    for (tree.nodes.items(.tag), 0..) |tag, index| {
        if (tag != .identifier) continue;
        const name = tree.tokenSlice(tree.nodes.items(.main_token)[index]);
        const is_part = for ([_][]const u8{ "sentinel", "alignment", "offset", "size" }) |part| {
            if (std.mem.eql(u8, name, part)) break true;
        } else false;
        if (!is_part) continue;
        const parent = parent_map[index];
        try std.testing.expect(tree.fullPtrType(@enumFromInt(parent)) != null);
        checked += 1;
    }
    // sentinel, alignment, alignment, offset, size
    try std.testing.expectEqual(@as(usize, 5), checked);
}

test "buildParentMap gives every node of a function body a parent" {
    const allocator = std.testing.allocator;
    const source: [:0]const u8 =
        \\const S = struct { a: u8, b: []const u8 };
        \\fn f(x: []const u8, n: u8) S {
        \\    const arr = [_]u8{ x[0] | n, n << 1 };
        \\    const s = S{ .a = arr[0] & 1, .b = x[1..] };
        \\    for (0..n) |i| {
        \\        _ = i;
        \\    }
        \\    const v = blk: {
        \\        if (n == 0) break :blk @as(u8, 1) | 2;
        \\        break :blk n ++ 1;
        \\    };
        \\    _ = v;
        \\    const p, const q = .{ n + 1, n + 2 };
        \\    var typed: [n * 2 + 1]u8 = undefined;
        \\    sw: switch (n) {
        \\        0 => continue :sw n + 1,
        \\        else => {},
        \\    }
        \\    _ = .{ p, q, &typed };
        \\    return s;
        \\}
    ;
    var tree = try compat.parseAst(allocator, source);
    defer tree.deinit(allocator);

    const parent_map = try buildParentMap(allocator, &tree);
    defer allocator.free(parent_map);

    const tags = tree.nodes.items(.tag);
    const body = for (tags, 0..) |tag, index| {
        if (tag == .fn_decl) break tree.nodes.items(.data)[index].node_and_node[1];
    } else return error.TestExpectedFnDecl;
    const first_token = tree.firstToken(body);
    const last_token = tree.lastToken(body);

    var checked: usize = 0;
    for (1..tags.len) |index| {
        const node: Ast.Node.Index = @enumFromInt(index);
        if (@intFromEnum(node) == @intFromEnum(body)) continue;
        if (tree.firstToken(node) < first_token or tree.lastToken(node) > last_token) continue;
        try std.testing.expect(parent_map[index] != 0);
        checked += 1;
    }
    try std.testing.expect(checked > 30);
}

test "buildParentMap links the expressions of a function signature to its prototype" {
    const allocator = std.testing.allocator;
    const source: [:0]const u8 =
        \\fn f(a: u32, b: [@sizeOf(u8)]u8) callconv(cc) @TypeOf(a - a) {
        \\    return a;
        \\}
    ;
    var tree = try compat.parseAst(allocator, source);
    defer tree.deinit(allocator);
    const parent_map = try buildParentMap(allocator, &tree);
    defer allocator.free(parent_map);

    var checked: usize = 0;
    for (tree.nodes.items(.tag), 0..) |tag, i| {
        switch (tag) {
            .sub => {
                try std.testing.expect(isInsideTypeOfOperand(&tree, @intCast(i), parent_map));
                checked += 1;
            },
            .array_type, .builtin_call_two => {
                try std.testing.expect(parent_map[i] != 0);
                checked += 1;
            },
            else => {},
        }
    }
    try std.testing.expectEqual(4, checked);
}

test "buildParentMap links container members to their container" {
    const allocator = std.testing.allocator;
    const source: [:0]const u8 =
        \\const Holder = struct {
        \\    const item = 1;
        \\    fn method() void {}
        \\};
    ;
    var tree = try compat.parseAst(allocator, source);
    defer tree.deinit(allocator);

    const parent_map = try buildParentMap(allocator, &tree);
    defer allocator.free(parent_map);

    const tags = tree.nodes.items(.tag);
    var container: u32 = 0;
    for (tags, 0..) |_, index| {
        var buffer: [2]Ast.Node.Index = undefined;
        if (tree.fullContainerDecl(&buffer, @enumFromInt(index)) != null) container = @intCast(index);
    }
    try std.testing.expect(container != 0);

    var buffer: [2]Ast.Node.Index = undefined;
    const full = tree.fullContainerDecl(&buffer, @enumFromInt(container)) orelse return error.TestExpectedContainer;
    const members = full.ast.members;
    try std.testing.expectEqual(@as(usize, 2), members.len);
    for (members) |member| {
        try std.testing.expectEqual(container, parent_map[@intFromEnum(member)]);
    }
}

test "isInsideTypeOfOperand tells unevaluated operands from evaluated code" {
    const allocator = std.testing.allocator;
    const source: [:0]const u8 =
        \\fn f(a: [3]u8) u8 {
        \\    const r: @TypeOf(a[1]) = a[2];
        \\    return r;
        \\}
    ;
    var tree = try compat.parseAst(allocator, source);
    defer tree.deinit(allocator);

    const parent_map = try buildParentMap(allocator, &tree);
    defer allocator.free(parent_map);

    const tags = tree.nodes.items(.tag);
    const main_tokens = tree.nodes.items(.main_token);
    var inside: u32 = 0;
    var outside: u32 = 0;
    for (tags, 0..) |tag, index| {
        if (tag != .array_access) continue;
        const index_token = main_tokens[index] + 1;
        if (std.mem.eql(u8, tree.tokenSlice(index_token), "1")) inside = @intCast(index);
        if (std.mem.eql(u8, tree.tokenSlice(index_token), "2")) outside = @intCast(index);
    }
    try std.testing.expect(inside != 0 and outside != 0);
    try std.testing.expect(isInsideTypeOfOperand(&tree, inside, parent_map));
    try std.testing.expect(!isInsideTypeOfOperand(&tree, outside, parent_map));
}
