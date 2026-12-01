const std = @import("std");
const Ast = std.zig.Ast;
const Rule = @import("../rule.zig").Rule;
const Source = @import("../source.zig").Source;
const Diagnostic = @import("../diagnostic.zig").Diagnostic;
const RuleError = @import("../rule.zig").RuleError;
const TypeContext = @import("../type_context.zig").TypeContext;
const ast_walk = @import("../ast_walk.zig");
const call_utils = @import("../analysis/call_utils.zig");
const type_exprs = @import("../analysis/type_exprs.zig");
const DeclIndex = @import("../types.zig").DeclIndex;
const TypeInfo = @import("../types.zig").TypeInfo;

/// Detects sentinel-terminated allocations that can cause memory mismatch bugs.
///
/// Sentinel-terminated allocations (e.g., `[:0]u8`) allocate `len + 1` bytes but
/// the slice length is `len`. Zig's allocator correctly handles freeing if the
/// slice type preserves sentinel information. However, if the slice is stored in
/// a non-sentinel type (e.g., `[]u8`), the sentinel info is lost and freeing will
/// cause an allocation size mismatch.
///
/// This rule warns about functions that create sentinel-terminated allocations:
/// - `readToEndAllocOptions` with non-null sentinel parameter
/// - `allocWithOptions` with non-null sentinel parameter
/// - `allocSentinel` (always creates sentinel-terminated allocation)
/// - `dupeZ` (always creates null-terminated copy)
/// - `allocPrintSentinel` (always creates sentinel-terminated string)
///
/// To fix: either use null sentinel if not needed, preserve the sentinel type,
/// or manually free with `ptr[0..len+1]` to include the sentinel byte.
pub const SentinelAllocRule = struct {
    pub const rule: Rule = .{
        .name = "sentinel-alloc",
        .checkFn = check,
    };

    const SentinelCallKind = enum {
        read_to_end_alloc_options, // sentinel is 5th param, optional
        alloc_with_options, // sentinel is 4th param, optional
        alloc_sentinel, // always sentinel
        dupe_z, // always null-terminated
        alloc_print_sentinel, // always sentinel
    };

    const StructField = struct {
        struct_name: []const u8,
        field_name: []const u8,
        has_sentinel: bool,
    };

    fn check(src: *Source, allocator: std.mem.Allocator, diagnostics: *std.ArrayList(Diagnostic)) RuleError!void {
        const tree = try src.ast();
        const tags = tree.nodes.items(.tag);
        const datas = tree.nodes.items(.data);
        const token_tags = tree.tokens.items(.tag);
        const main_tokens = tree.nodes.items(.main_token);

        var type_ctx = TypeContext.init(allocator, src);
        defer type_ctx.deinit();
        const decl_index = type_ctx.getDeclIndex();

        const parent_map = try allocator.alloc(u32, tags.len);
        defer allocator.free(parent_map);
        @memset(parent_map, 0);
        for (0..tags.len) |i| {
            switch (tags[i]) {
                .fn_decl,
                .test_decl,
                .simple_var_decl,
                .local_var_decl,
                .global_var_decl,
                .aligned_var_decl,
                => ast_walk.fillParentMap(tree, @intCast(i), parent_map),
                else => {},
            }
        }

        const full_parent_map = try allocator.alloc(u32, tags.len);
        defer allocator.free(full_parent_map);
        @memset(full_parent_map, 0);
        for (0..tags.len) |i| {
            switch (tags[i]) {
                .fn_decl,
                .test_decl,
                .simple_var_decl,
                .local_var_decl,
                .global_var_decl,
                .aligned_var_decl,
                => ast_walk.fillCompleteParentMap(tree, @intCast(i), full_parent_map),
                else => {},
            }
        }

        var struct_fields: std.ArrayList(StructField) = .empty;
        defer struct_fields.deinit(allocator);
        try collectStructFieldSentinels(allocator, tree, tags, datas, token_tags, main_tokens, &struct_fields);

        for (0..tags.len) |i| {
            const node_idx: Ast.Node.Index = @enumFromInt(i);
            const tag = tags[i];

            // Look for function calls
            if (!call_utils.isCallNode(tag)) continue;

            // Get the full call information
            var buf: [1]Ast.Node.Index = undefined;
            const full_call = tree.fullCall(&buf, node_idx) orelse continue;

            // Check if this is a method call (field_access on left side)
            const callee_idx = @intFromEnum(full_call.ast.fn_expr);
            if (callee_idx >= tags.len) continue;
            if (tags[callee_idx] != .field_access) continue;

            // Get the method name
            const field_access_data = datas[callee_idx].node_and_token;
            const field_token = field_access_data[1];
            if (field_token >= token_tags.len or token_tags[field_token] != .identifier) continue;
            const method_name = tree.tokenSlice(field_token);

            // Identify the kind of sentinel call
            const call_kind: ?SentinelCallKind = if (std.mem.eql(u8, method_name, "readToEndAllocOptions"))
                .read_to_end_alloc_options
            else if (std.mem.eql(u8, method_name, "allocWithOptions"))
                .alloc_with_options
            else if (std.mem.eql(u8, method_name, "allocSentinel"))
                .alloc_sentinel
            else if (std.mem.eql(u8, method_name, "dupeZ"))
                .dupe_z
            else if (std.mem.eql(u8, method_name, "allocPrintSentinel"))
                .alloc_print_sentinel
            else
                null;

            const kind = call_kind orelse continue;

            // Check if this is a sentinel allocation that should warn
            const should_warn = switch (kind) {
                .read_to_end_alloc_options => blk: {
                    // Sentinel is the 5th parameter (index 4)
                    if (full_call.ast.params.len < 5) break :blk false;
                    break :blk !isNullLiteral(tree, tags, token_tags, main_tokens, full_call.ast.params[4]);
                },
                .alloc_with_options => blk: {
                    // Sentinel is the 4th parameter (index 3)
                    if (full_call.ast.params.len < 4) break :blk false;
                    break :blk !isNullLiteral(tree, tags, token_tags, main_tokens, full_call.ast.params[3]);
                },
                // These always create sentinel-terminated allocations
                .alloc_sentinel, .dupe_z, .alloc_print_sentinel => true,
            };

            if (!should_warn) continue;
            if (isSentinelPreserved(
                tree,
                tags,
                datas,
                token_tags,
                main_tokens,
                parent_map,
                full_parent_map,
                struct_fields.items,
                &type_ctx,
                decl_index,
                @intCast(i),
            )) {
                continue;
            }

            // Emit warning
            const token_starts = tree.tokens.items(.start);
            const call_token = main_tokens[callee_idx];
            const byte_offset = token_starts[call_token];
            const loc = try src.byteToLocation(byte_offset);

            const message = switch (kind) {
                .read_to_end_alloc_options => "readToEndAllocOptions with non-null sentinel allocates len+1 bytes; if stored as []u8, freeing will cause size mismatch",
                .alloc_with_options => "allocWithOptions with non-null sentinel allocates len+1 bytes; if stored as []T, freeing will cause size mismatch",
                .alloc_sentinel => "allocSentinel allocates len+1 bytes; if stored as []T, freeing will cause size mismatch",
                .dupe_z => "dupeZ allocates len+1 bytes for null terminator; if stored as []T, freeing will cause size mismatch",
                .alloc_print_sentinel => "allocPrintSentinel allocates len+1 bytes; if stored as []u8, freeing will cause size mismatch",
            };

            const diag = try Diagnostic.initAtLocation(
                allocator,
                src.getFilePath(),
                rule.name,
                .warning,
                message,
                loc.line,
                loc.column,
            );
            try diagnostics.append(allocator, diag);
        }
    }

    fn isSentinelPreserved(
        tree: *const Ast,
        tags: []const Ast.Node.Tag,
        datas: []const Ast.Node.Data,
        token_tags: []const std.zig.Token.Tag,
        main_tokens: []const Ast.TokenIndex,
        parent_map: []const u32,
        full_parent_map: []const u32,
        struct_fields: []const StructField,
        type_ctx: *TypeContext,
        decl_index: ?*const DeclIndex,
        call_node: u32,
    ) bool {
        const context_type = findContextType(
            tree,
            tags,
            datas,
            token_tags,
            main_tokens,
            parent_map,
            full_parent_map,
            struct_fields,
            type_ctx,
            decl_index,
            call_node,
        ) orelse return false;
        return context_type.hasSentinel();
    }

    fn findContextType(
        tree: *const Ast,
        tags: []const Ast.Node.Tag,
        datas: []const Ast.Node.Data,
        token_tags: []const std.zig.Token.Tag,
        main_tokens: []const Ast.TokenIndex,
        parent_map: []const u32,
        full_parent_map: []const u32,
        struct_fields: []const StructField,
        type_ctx: *TypeContext,
        decl_index: ?*const DeclIndex,
        call_node: u32,
    ) ?TypeInfo {
        if (call_utils.resolveResultLocationType(tree, type_ctx, parent_map, call_node)) |ti| {
            if (!isUnknownTypeInfo(ti)) return ti;
        }

        var node = call_node;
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
                            var buf: [2]Ast.Node.Index = undefined;
                            const params = tree.builtinCallParams(&buf, @enumFromInt(parent)) orelse return null;
                            if (params.len < 2) return null;
                            const type_node = @intFromEnum(params[0]);
                            const value_node = @intFromEnum(params[1]);
                            if (!ast_walk.isAncestor(value_node, call_node, parent_map)) {
                                return null;
                            }
                            if (decl_index) |index| {
                                return index.getTypeFromAstNode(type_node);
                            }
                            if (typeInfoFromTypeNode(tree, tags, datas, type_node)) |ti| {
                                return ti;
                            }
                        }
                    }
                    return null;
                },
                .simple_var_decl, .local_var_decl, .global_var_decl, .aligned_var_decl => {
                    const full = tree.fullVarDecl(@enumFromInt(parent)) orelse return null;
                    const type_node_opt = full.ast.type_node.unwrap();
                    if (type_node_opt) |type_node| {
                        if (decl_index) |index| {
                            if (index.getTypeFromAstNode(@intFromEnum(type_node))) |ti| {
                                return ti;
                            }
                        }
                        if (typeInfoFromTypeNode(tree, tags, datas, @intFromEnum(type_node))) |ti| {
                            return ti;
                        }
                    }
                    if (full.ast.init_node.unwrap()) |init_node| {
                        if (ast_walk.isAncestor(@intFromEnum(init_node), call_node, parent_map)) {
                            if (type_ctx.getExpressionTypeStrict(@intFromEnum(init_node))) |ti| {
                                if (!isUnknownTypeInfo(ti)) {
                                    return ti;
                                }
                            }
                            if (type_node_opt == null and isPlainInitChain(tree, tags, datas, parent_map, call_node, @intFromEnum(init_node))) {
                                const flow: LocalFlow = .{
                                    .tree = tree,
                                    .tags = tags,
                                    .datas = datas,
                                    .token_tags = token_tags,
                                    .main_tokens = main_tokens,
                                    .parent_map = full_parent_map,
                                    .struct_fields = struct_fields,
                                    .type_ctx = type_ctx,
                                    .decl_index = decl_index,
                                };
                                if (!flow.localLosesSentinel(parent, 0)) {
                                    return .{ .kind = .slice, .sentinel = .{ .value = 0 } };
                                }
                            }
                        }
                    }
                    return null;
                },
                .@"return" => {
                    if (findAncestorFn(tags, parent_map, parent)) |fn_node| {
                        if (type_ctx.getContainingFunctionReturnType(fn_node)) |ti| {
                            if (!isUnknownTypeInfo(ti)) {
                                return ti;
                            }
                        }
                        if (returnTypeInfoFromFn(tree, tags, datas, fn_node)) |ti| {
                            return ti;
                        }
                    }
                    return null;
                },
                else => {
                    if (isAssignTag(tags[parent])) {
                        const pair = datas[parent].node_and_node;
                        const lhs = @intFromEnum(pair[0]);
                        const rhs = @intFromEnum(pair[1]);
                        if (ast_walk.isAncestor(rhs, call_node, parent_map)) {
                            if (type_ctx.getExpressionTypeStrict(lhs)) |ti| {
                                if (!isUnknownTypeInfo(ti)) {
                                    return ti;
                                }
                            }
                            if (tags[lhs] == .identifier) {
                                if (findVarDeclTypeInfo(tree, tags, datas, token_tags, lhs)) |ti| {
                                    return ti;
                                }
                            } else if (tags[lhs] == .field_access) {
                                if (findFieldAccessTypeInfo(tree, tags, datas, token_tags, main_tokens, struct_fields, lhs)) |ti| {
                                    return ti;
                                }
                            }
                        }
                    }
                    return null;
                },
            }
        }
        return null;
    }

    /// Tracks where an un-annotated local initialised from a sentinel allocation flows.
    /// The local keeps the allocation's sentinel type, so the allocation is only a problem
    /// when one of the local's uses coerces it into a type without a sentinel, or when the
    /// use cannot be classified. Unknown uses count as a loss: the rule keeps reporting
    /// what it cannot prove safe.
    const LocalFlow = struct {
        tree: *const Ast,
        tags: []const Ast.Node.Tag,
        datas: []const Ast.Node.Data,
        token_tags: []const std.zig.Token.Tag,
        main_tokens: []const Ast.TokenIndex,
        parent_map: []const u32,
        struct_fields: []const StructField,
        type_ctx: *TypeContext,
        decl_index: ?*const DeclIndex,

        const max_alias_depth = 4;

        /// Container methods that take ownership of the slice they receive.
        const storing_methods = [_][]const u8{
            "append",
            "appendAssumeCapacity",
            "put",
            "putNoClobber",
            "putAssumeCapacity",
            "putAssumeCapacityNoClobber",
            "push",
            "prepend",
            "insert",
            "add",
        };

        /// Builtins that only read or fill the slice. Every other builtin may store or retype it.
        const borrowing_builtins = [_][]const u8{
            "@memcpy",
            "@memset",
            "@memmove",
            "@TypeOf",
            "@sizeOf",
            "@alignOf",
            "@intFromPtr",
            "@min",
            "@max",
            "@field",
        };

        fn localLosesSentinel(self: LocalFlow, decl_node: u32, depth: u32) bool {
            if (depth > max_alias_depth) return true;
            const full = self.tree.fullVarDecl(@enumFromInt(decl_node)) orelse return true;
            const name_token = full.ast.mut_token + 1;
            if (name_token >= self.token_tags.len or self.token_tags[name_token] != .identifier) return true;
            const name = self.tree.tokenSlice(name_token);

            const block = self.parent_map[decl_node];
            if (block == 0 or !isBlockTag(self.tags[block])) return true;
            const decl_end = self.tree.lastToken(@enumFromInt(decl_node));

            for (self.tags, 0..) |tag, i| {
                if (tag != .identifier) continue;
                const token = self.main_tokens[i];
                if (token <= decl_end) continue;
                if (!std.mem.eql(u8, self.tree.tokenSlice(token), name)) continue;
                if (!self.isInside(block, @intCast(i))) continue;
                if (self.useLosesSentinel(@intCast(i), depth)) return true;
            }
            return false;
        }

        fn isInside(self: LocalFlow, ancestor: u32, node: u32) bool {
            var current = node;
            while (current < self.parent_map.len) {
                const parent = self.parent_map[current];
                if (parent == 0) return false;
                if (parent == ancestor) return true;
                current = parent;
            }
            return false;
        }

        fn useLosesSentinel(self: LocalFlow, ident: u32, depth: u32) bool {
            var use = ident;
            var parent = self.parent_map[use];
            var sentinel_dropped = false;
            while (parent != 0) {
                switch (self.tags[parent]) {
                    .grouped_expression => {},
                    .slice, .slice_open, .slice_sentinel => {
                        const sliced = self.tree.fullSlice(@enumFromInt(parent)) orelse return true;
                        if (@intFromEnum(sliced.ast.sliced) != use) return false;
                        if (self.tags[parent] == .slice) sentinel_dropped = true;
                    },
                    else => break,
                }
                use = parent;
                parent = self.parent_map[use];
            }
            if (parent == 0) return true;

            switch (self.tags[parent]) {
                .field_access,
                .array_access,
                .equal_equal,
                .bang_equal,
                .address_of,
                .for_simple,
                .@"for",
                .@"switch",
                .switch_comma,
                => return false,
                .array_init,
                .array_init_comma,
                .array_init_one,
                .array_init_one_comma,
                .array_init_dot,
                .array_init_dot_comma,
                .array_init_dot_two,
                .array_init_dot_two_comma,
                => return self.arrayElementLosesSentinel(parent),
                .@"return" => {
                    const fn_node = findAncestorFn(self.tags, self.parent_map, parent) orelse return true;
                    return !self.fnReturnKeepsSentinel(fn_node);
                },
                .call, .call_comma, .call_one, .call_one_comma => return self.callTakesOwnership(parent, use),
                .assign => {
                    const pair = self.datas[parent].node_and_node;
                    if (@intFromEnum(pair[1]) != use) return false;
                    return !self.storeTargetKeepsSentinel(@intFromEnum(pair[0]));
                },
                .simple_var_decl, .local_var_decl, .global_var_decl, .aligned_var_decl => {
                    const full = self.tree.fullVarDecl(@enumFromInt(parent)) orelse return true;
                    const init_node = full.ast.init_node.unwrap() orelse return true;
                    if (@intFromEnum(init_node) != use) return true;
                    if (full.ast.type_node.unwrap()) |type_node| {
                        return !self.typeNodeKeepsSentinel(@intFromEnum(type_node));
                    }
                    if (sentinel_dropped) return true;
                    return self.localLosesSentinel(parent, depth + 1);
                },
                .builtin_call, .builtin_call_comma, .builtin_call_two, .builtin_call_two_comma => {
                    const name = type_exprs.builtinCallName(self.tree, parent) orelse return true;
                    if (std.mem.eql(u8, name, "@as")) {
                        var buf: [2]Ast.Node.Index = undefined;
                        const params = self.tree.builtinCallParams(&buf, @enumFromInt(parent)) orelse return true;
                        if (params.len < 2 or @intFromEnum(params[1]) != use) return true;
                        return !self.typeNodeKeepsSentinel(@intFromEnum(params[0]));
                    }
                    for (borrowing_builtins) |borrowing| {
                        if (std.mem.eql(u8, name, borrowing)) return false;
                    }
                    return true;
                },
                .struct_init,
                .struct_init_comma,
                .struct_init_one,
                .struct_init_one_comma,
                .struct_init_dot,
                .struct_init_dot_comma,
                .struct_init_dot_two,
                .struct_init_dot_two_comma,
                => return self.structFieldLosesSentinel(parent, use),
                else => return true,
            }
        }

        fn fnReturnKeepsSentinel(self: LocalFlow, fn_node: u32) bool {
            if (self.type_ctx.getContainingFunctionReturnType(fn_node)) |ti| {
                if (!isUnknownTypeInfo(ti)) return ti.hasSentinel();
            }
            const ti = returnTypeInfoFromFn(self.tree, self.tags, self.datas, fn_node) orelse return false;
            return ti.hasSentinel();
        }

        fn typeNodeKeepsSentinel(self: LocalFlow, type_node: u32) bool {
            if (self.decl_index) |index| {
                if (index.getTypeFromAstNode(type_node)) |ti| {
                    if (!isUnknownTypeInfo(ti)) return ti.hasSentinel();
                }
            }
            const ti = typeInfoFromTypeNode(self.tree, self.tags, self.datas, type_node) orelse return false;
            return ti.hasSentinel();
        }

        fn storeTargetKeepsSentinel(self: LocalFlow, lhs: u32) bool {
            if (self.tags[lhs] == .identifier and std.mem.eql(u8, self.tree.tokenSlice(self.main_tokens[lhs]), "_")) return true;
            if (self.type_ctx.getExpressionTypeStrict(lhs)) |ti| {
                if (!isUnknownTypeInfo(ti)) return ti.hasSentinel();
            }
            const ti = switch (self.tags[lhs]) {
                .identifier => findVarDeclTypeInfo(self.tree, self.tags, self.datas, self.token_tags, lhs),
                .field_access => findFieldAccessTypeInfo(self.tree, self.tags, self.datas, self.token_tags, self.main_tokens, self.struct_fields, lhs),
                else => null,
            };
            return (ti orelse return false).hasSentinel();
        }

        /// A typed array initialiser stores the element in its element type. An anonymous
        /// `.{ ... }` has no type of its own and counts as borrowed only as a call argument.
        fn arrayElementLosesSentinel(self: LocalFlow, init_node: u32) bool {
            var buf: [2]Ast.Node.Index = undefined;
            const full = self.tree.fullArrayInit(&buf, @enumFromInt(init_node)) orelse return true;
            if (full.ast.type_expr.unwrap()) |type_expr| {
                const array = self.tree.fullArrayType(type_expr) orelse return true;
                return !self.typeNodeKeepsSentinel(@intFromEnum(array.ast.elem_type));
            }

            var node = init_node;
            var parent = self.parent_map[node];
            while (parent != 0 and (self.tags[parent] == .address_of or self.tags[parent] == .grouped_expression)) {
                node = parent;
                parent = self.parent_map[node];
            }
            if (parent == 0) return true;
            return switch (self.tags[parent]) {
                .call, .call_comma, .call_one, .call_one_comma => false,
                else => true,
            };
        }

        fn structFieldLosesSentinel(self: LocalFlow, init_node: u32, value_node: u32) bool {
            var buf: [2]Ast.Node.Index = undefined;
            const full = self.tree.fullStructInit(&buf, @enumFromInt(init_node)) orelse return true;
            const first = self.tree.firstToken(@enumFromInt(value_node));
            if (first < 2) return true;
            // Positional entries belong to a tuple, which is not a store into a typed field.
            if (self.token_tags[first - 1] != .equal) return false;
            if (self.token_tags[first - 2] != .identifier) return true;
            const field_name = self.tree.tokenSlice(first - 2);

            const type_expr = full.ast.type_expr.unwrap() orelse return true;
            const type_idx = @intFromEnum(type_expr);
            if (self.tags[type_idx] != .identifier) return true;
            const struct_name = self.tree.tokenSlice(self.main_tokens[type_idx]);
            const has_sentinel = findStructFieldSentinel(self.struct_fields, struct_name, field_name) orelse return true;
            return !has_sentinel;
        }

        fn callTakesOwnership(self: LocalFlow, call_node: u32, arg_node: u32) bool {
            var buf: [1]Ast.Node.Index = undefined;
            const call = self.tree.fullCall(&buf, @enumFromInt(call_node)) orelse return true;
            const callee: u32 = @intFromEnum(call.ast.fn_expr);
            if (callee == arg_node) return false;

            var arg_index: ?usize = null;
            for (call.ast.params, 0..) |param, i| {
                if (@intFromEnum(param) == arg_node) arg_index = i;
            }
            const index = arg_index orelse return true;

            switch (self.tags[callee]) {
                .field_access => {
                    const method_token = self.datas[callee].node_and_token[1];
                    const method = self.tree.tokenSlice(method_token);
                    for (storing_methods) |storing| {
                        if (std.mem.eql(u8, method, storing)) return true;
                    }
                    return false;
                },
                .identifier => return self.fnParamTakesMutableSlice(self.tree.tokenSlice(self.main_tokens[callee]), index),
                else => return false,
            }
        }

        /// A plain `[]T` parameter of a function in this file may own the slice it receives;
        /// `[]const T`, sentinel slices and everything unresolved are treated as borrowing.
        fn fnParamTakesMutableSlice(self: LocalFlow, fn_name: []const u8, param_index: usize) bool {
            for (self.tags, 0..) |tag, i| {
                if (tag != .fn_decl) continue;
                var buf: [1]Ast.Node.Index = undefined;
                const proto = self.tree.fullFnProto(&buf, self.datas[i].node_and_node[0]) orelse continue;
                const name_token = proto.name_token orelse continue;
                if (!std.mem.eql(u8, self.tree.tokenSlice(name_token), fn_name)) continue;

                var it = proto.iterate(self.tree);
                var current: usize = 0;
                while (it.next()) |param| : (current += 1) {
                    if (current != param_index) continue;
                    const type_expr = param.type_expr orelse return false;
                    const type_idx: u32 = @intFromEnum(type_expr);
                    if (self.tags[type_idx] != .ptr_type_aligned and self.tags[type_idx] != .ptr_type) return false;
                    const ptr = self.tree.fullPtrType(@enumFromInt(type_idx)) orelse return false;
                    if (ptr.size == .slice and ptr.const_token == null and ptr.ast.sentinel == .none) return true;
                }
            }
            return false;
        }
    };

    fn isBlockTag(tag: Ast.Node.Tag) bool {
        return switch (tag) {
            .block, .block_semicolon, .block_two, .block_two_semicolon => true,
            else => false,
        };
    }

    /// True when `call_node` reaches `init_node` only through `try`, parentheses and the
    /// operand side of `catch`, so the declared local has exactly the call's own type.
    fn isPlainInitChain(
        tree: *const Ast,
        tags: []const Ast.Node.Tag,
        datas: []const Ast.Node.Data,
        parent_map: []const u32,
        call_node: u32,
        init_node: u32,
    ) bool {
        var node = call_node;
        while (node != init_node) {
            const parent = parent_map[node];
            if (parent == 0) return false;
            switch (tags[parent]) {
                .grouped_expression, .@"try" => {},
                .@"catch" => {
                    const pair = datas[parent].node_and_node;
                    if (@intFromEnum(pair[0]) != node) return false;
                    if (!neverCompletes(tree, tags, @intFromEnum(pair[1]))) return false;
                },
                else => return false,
            }
            node = parent;
        }
        return true;
    }

    /// True for a `catch` fallback that cannot produce a value: `return`, `unreachable`,
    /// `@panic`, `break`, `continue`, or a block that ends in one of them. A fallback that yields a
    /// value can merge a non-sentinel type into the local.
    fn neverCompletes(tree: *const Ast, tags: []const Ast.Node.Tag, node: u32) bool {
        switch (tags[node]) {
            .@"return", .unreachable_literal, .@"break", .@"continue" => return true,
            .builtin_call, .builtin_call_comma, .builtin_call_two, .builtin_call_two_comma => {
                const name = type_exprs.builtinCallName(tree, node) orelse return false;
                return std.mem.eql(u8, name, "@panic") or std.mem.eql(u8, name, "@trap");
            },
            .block, .block_semicolon, .block_two, .block_two_semicolon => {
                var stmts: [ast_walk.max_block_statements]u32 = undefined;
                const count = ast_walk.getBlockStatements(tree, node, &stmts) orelse return false;
                return count > 0 and neverCompletes(tree, tags, stmts[count - 1]);
            },
            else => return false,
        }
    }

    fn isAssignTag(tag: Ast.Node.Tag) bool {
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

    fn isUnknownTypeInfo(info: TypeInfo) bool {
        return info.kind == .unknown and info.type_str == null and !info.hasSentinel();
    }

    fn findAncestorFn(tags: []const Ast.Node.Tag, parent_map: []const u32, start_node: u32) ?u32 {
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

    fn typeInfoFromTypeNode(
        tree: *const Ast,
        tags: []const Ast.Node.Tag,
        datas: []const Ast.Node.Data,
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

    fn findVarDeclTypeInfo(
        tree: *const Ast,
        tags: []const Ast.Node.Tag,
        datas: []const Ast.Node.Data,
        token_tags: []const std.zig.Token.Tag,
        ident_node: u32,
    ) ?TypeInfo {
        const main_tokens = tree.nodes.items(.main_token);
        const ident_token = main_tokens[ident_node];
        if (ident_token >= token_tags.len or token_tags[ident_token] != .identifier) return null;
        const name = tree.tokenSlice(ident_token);

        for (0..tags.len) |i| {
            const node_idx: u32 = @intCast(i);
            if (tags[node_idx] != .simple_var_decl and
                tags[node_idx] != .aligned_var_decl and
                tags[node_idx] != .local_var_decl and
                tags[node_idx] != .global_var_decl)
            {
                continue;
            }

            const full = tree.fullVarDecl(@enumFromInt(node_idx)) orelse continue;
            const name_token = full.ast.mut_token + 1;
            if (name_token >= token_tags.len or token_tags[name_token] != .identifier) continue;
            if (!std.mem.eql(u8, tree.tokenSlice(name_token), name)) continue;

            if (full.ast.type_node.unwrap()) |type_node| {
                if (typeInfoFromTypeNode(tree, tags, datas, @intFromEnum(type_node))) |ti| {
                    return ti;
                }
            }
        }
        return null;
    }

    fn findFieldAccessTypeInfo(
        tree: *const Ast,
        tags: []const Ast.Node.Tag,
        datas: []const Ast.Node.Data,
        token_tags: []const std.zig.Token.Tag,
        main_tokens: []const Ast.TokenIndex,
        struct_fields: []const StructField,
        field_access_node: u32,
    ) ?TypeInfo {
        const field_access_data = datas[field_access_node].node_and_token;
        const base_node = @intFromEnum(field_access_data[0]);
        const field_token = field_access_data[1];
        if (field_token >= token_tags.len or token_tags[field_token] != .identifier) return null;
        const field_name = tree.tokenSlice(field_token);

        if (base_node >= tags.len or tags[base_node] != .identifier) return null;
        const base_token = main_tokens[base_node];
        if (base_token >= token_tags.len or token_tags[base_token] != .identifier) return null;
        const base_name = tree.tokenSlice(base_token);

        const type_name = findVarDeclTypeName(tree, tags, token_tags, base_name) orelse return null;
        if (findStructFieldSentinel(struct_fields, type_name, field_name)) |has_sentinel| {
            return if (has_sentinel)
                TypeInfo{ .kind = .slice, .sentinel = .{ .value = 0 } }
            else
                TypeInfo{ .kind = .slice };
        }

        return null;
    }

    fn findVarDeclTypeName(
        tree: *const Ast,
        tags: []const Ast.Node.Tag,
        token_tags: []const std.zig.Token.Tag,
        name: []const u8,
    ) ?[]const u8 {
        const main_tokens = tree.nodes.items(.main_token);
        for (0..tags.len) |i| {
            const node_idx: u32 = @intCast(i);
            if (tags[node_idx] != .simple_var_decl and
                tags[node_idx] != .aligned_var_decl and
                tags[node_idx] != .local_var_decl and
                tags[node_idx] != .global_var_decl)
            {
                continue;
            }

            const full = tree.fullVarDecl(@enumFromInt(node_idx)) orelse continue;
            const name_token = full.ast.mut_token + 1;
            if (name_token >= token_tags.len or token_tags[name_token] != .identifier) continue;
            if (!std.mem.eql(u8, tree.tokenSlice(name_token), name)) continue;

            if (full.ast.type_node.unwrap()) |type_node| {
                const type_idx = @intFromEnum(type_node);
                if (type_idx < tags.len and tags[type_idx] == .identifier) {
                    const type_token = main_tokens[type_idx];
                    if (type_token < token_tags.len and token_tags[type_token] == .identifier) {
                        return tree.tokenSlice(type_token);
                    }
                }
            }
        }
        return null;
    }

    fn findStructFieldSentinel(struct_fields: []const StructField, struct_name: []const u8, field_name: []const u8) ?bool {
        for (struct_fields) |field| {
            if (std.mem.eql(u8, field.struct_name, struct_name) and std.mem.eql(u8, field.field_name, field_name)) {
                return field.has_sentinel;
            }
        }
        return null;
    }

    fn collectStructFieldSentinels(
        allocator: std.mem.Allocator,
        tree: *const Ast,
        tags: []const Ast.Node.Tag,
        datas: []const Ast.Node.Data,
        token_tags: []const std.zig.Token.Tag,
        main_tokens: []const Ast.TokenIndex,
        out: *std.ArrayList(StructField),
    ) !void {
        for (0..tags.len) |i| {
            const node_idx: u32 = @intCast(i);
            if (tags[node_idx] != .simple_var_decl and
                tags[node_idx] != .aligned_var_decl and
                tags[node_idx] != .global_var_decl)
            {
                continue;
            }

            const full = tree.fullVarDecl(@enumFromInt(node_idx)) orelse continue;
            const init_node = full.ast.init_node.unwrap() orelse continue;
            const init_idx: u32 = @intFromEnum(init_node);
            if (init_idx >= tags.len) continue;
            if (!isStructContainer(tags, main_tokens, token_tags, init_idx)) continue;

            const name_token = full.ast.mut_token + 1;
            if (name_token >= token_tags.len or token_tags[name_token] != .identifier) continue;
            const struct_name = tree.tokenSlice(name_token);

            var member_buf: [2]Ast.Node.Index = undefined;
            const members = getContainerMembers(tree, tags, init_idx, &member_buf) orelse continue;
            for (members) |member| {
                const member_idx: u32 = @intFromEnum(member);
                if (!isContainerField(tags[member_idx])) continue;

                const field_name = fieldNameFromNode(tree, token_tags, member_idx) orelse continue;
                const field = tree.fullContainerField(@enumFromInt(member_idx)) orelse continue;
                if (field.ast.type_expr.unwrap()) |type_node| {
                    const field_type = typeInfoFromTypeNode(tree, tags, datas, @intFromEnum(type_node)) orelse TypeInfo.initUnknown();
                    try out.append(allocator, .{
                        .struct_name = struct_name,
                        .field_name = field_name,
                        .has_sentinel = field_type.hasSentinel(),
                    });
                }
            }
        }
    }

    fn returnTypeInfoFromFn(
        tree: *const Ast,
        tags: []const Ast.Node.Tag,
        datas: []const Ast.Node.Data,
        fn_node: u32,
    ) ?TypeInfo {
        if (fn_node >= tags.len or tags[fn_node] != .fn_decl) return null;
        var buf: [1]Ast.Node.Index = undefined;
        const fn_proto = tree.fullFnProto(&buf, @enumFromInt(fn_node)) orelse return null;
        const ret_type_node = @intFromEnum(fn_proto.ast.return_type);
        return typeInfoFromTypeNode(tree, tags, datas, ret_type_node);
    }

    fn getContainerMembers(tree: *const Ast, tags: []const Ast.Node.Tag, node_idx: u32, buf: *[2]Ast.Node.Index) ?[]const Ast.Node.Index {
        return switch (tags[node_idx]) {
            .container_decl, .container_decl_trailing => tree.containerDecl(@enumFromInt(node_idx)).ast.members,
            .container_decl_two, .container_decl_two_trailing => tree.containerDeclTwo(buf, @enumFromInt(node_idx)).ast.members,
            .container_decl_arg, .container_decl_arg_trailing => tree.containerDeclArg(@enumFromInt(node_idx)).ast.members,
            .tagged_union, .tagged_union_trailing => tree.taggedUnion(@enumFromInt(node_idx)).ast.members,
            .tagged_union_enum_tag, .tagged_union_enum_tag_trailing => tree.taggedUnionEnumTag(@enumFromInt(node_idx)).ast.members,
            .tagged_union_two, .tagged_union_two_trailing => tree.taggedUnionTwo(buf, @enumFromInt(node_idx)).ast.members,
            else => null,
        };
    }

    fn isStructContainer(
        tags: []const Ast.Node.Tag,
        main_tokens: []const Ast.TokenIndex,
        token_tags: []const std.zig.Token.Tag,
        node_idx: u32,
    ) bool {
        if (node_idx >= tags.len) return false;
        if (!isContainerDecl(tags[node_idx])) return false;
        const token = main_tokens[node_idx];
        if (token >= token_tags.len) return false;
        return token_tags[token] == .keyword_struct;
    }

    fn isContainerDecl(tag: Ast.Node.Tag) bool {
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

    fn isContainerField(tag: Ast.Node.Tag) bool {
        return switch (tag) {
            .container_field,
            .container_field_init,
            .container_field_align,
            => true,
            else => false,
        };
    }

    fn fieldNameFromNode(
        tree: *const Ast,
        token_tags: []const std.zig.Token.Tag,
        field_node: u32,
    ) ?[]const u8 {
        const main_tokens = tree.nodes.items(.main_token);
        const token = main_tokens[field_node];
        if (token >= token_tags.len or token_tags[token] != .identifier) return null;
        return tree.tokenSlice(token);
    }

    fn isNullLiteral(
        tree: *const Ast,
        tags: []const Ast.Node.Tag,
        token_tags: []const std.zig.Token.Tag,
        main_tokens: []const Ast.TokenIndex,
        param: Ast.Node.Index,
    ) bool {
        const param_idx = @intFromEnum(param);
        if (param_idx >= tags.len) return false;

        if (tags[param_idx] == .identifier) {
            const token = main_tokens[param_idx];
            if (token < token_tags.len and token_tags[token] == .identifier) {
                const value = tree.tokenSlice(token);
                return std.mem.eql(u8, value, "null");
            }
        }
        return false;
    }
};

test "sentinel_alloc detects readToEndAllocOptions with non-null sentinel" {
    const testing = std.testing;
    const alloc = testing.allocator;

    const code: [:0]const u8 =
        \\const std = @import("std");
        \\fn foo() void {
        \\    const file = std.fs.cwd().openFile("test.txt", .{}) catch return;
        \\    defer file.close();
        \\    const content: []u8 = file.readToEndAllocOptions(
        \\        std.heap.page_allocator,
        \\        1024,
        \\        null,
        \\        @alignOf(u8),
        \\        0,
        \\    ) catch return;
        \\    _ = content;
        \\}
    ;

    var source = Source.init(alloc, "test.zig", code);
    defer source.deinit();

    var diagnostics: std.ArrayList(Diagnostic) = .empty;
    defer {
        for (diagnostics.items) |*diag| {
            diag.deinit(alloc);
        }
        diagnostics.deinit(alloc);
    }

    try SentinelAllocRule.rule.checkFn(&source, alloc, &diagnostics);
    try testing.expectEqual(@as(usize, 1), diagnostics.items.len);
    try testing.expectEqualStrings("sentinel-alloc", diagnostics.items[0].rule_id);
}

test "sentinel_alloc ignores null sentinel" {
    const testing = std.testing;
    const alloc = testing.allocator;

    const code: [:0]const u8 =
        \\const std = @import("std");
        \\fn foo() void {
        \\    const file = std.fs.cwd().openFile("test.txt", .{}) catch return;
        \\    defer file.close();
        \\    const content = file.readToEndAllocOptions(
        \\        std.heap.page_allocator,
        \\        1024,
        \\        null,
        \\        @alignOf(u8),
        \\        null,
        \\    ) catch return;
        \\    _ = content;
        \\}
    ;

    var source = Source.init(alloc, "test.zig", code);
    defer source.deinit();

    var diagnostics: std.ArrayList(Diagnostic) = .empty;
    defer {
        for (diagnostics.items) |*diag| {
            diag.deinit(alloc);
        }
        diagnostics.deinit(alloc);
    }

    try SentinelAllocRule.rule.checkFn(&source, alloc, &diagnostics);
    try testing.expectEqual(@as(usize, 0), diagnostics.items.len);
}

test "sentinel_alloc detects dupeZ stored as non-sentinel" {
    const testing = std.testing;
    const alloc = testing.allocator;

    const code: [:0]const u8 =
        \\const std = @import("std");
        \\fn foo(allocator: std.mem.Allocator) void {
        \\    const s: []u8 = allocator.dupeZ(u8, "hello") catch return;
        \\    _ = s;
        \\}
    ;

    var source = Source.init(alloc, "test.zig", code);
    defer source.deinit();

    var diagnostics: std.ArrayList(Diagnostic) = .empty;
    defer {
        for (diagnostics.items) |*diag| {
            diag.deinit(alloc);
        }
        diagnostics.deinit(alloc);
    }

    try SentinelAllocRule.rule.checkFn(&source, alloc, &diagnostics);
    try testing.expectEqual(@as(usize, 1), diagnostics.items.len);
    try testing.expect(std.mem.indexOf(u8, diagnostics.items[0].message, "dupeZ") != null);
}

test "sentinel_alloc ignores dupeZ stored as sentinel" {
    const testing = std.testing;
    const alloc = testing.allocator;

    const code: [:0]const u8 =
        \\const std = @import("std");
        \\fn foo(allocator: std.mem.Allocator) void {
        \\    const s: [:0]u8 = allocator.dupeZ(u8, "hello") catch return;
        \\    _ = s;
        \\}
    ;

    var source = Source.init(alloc, "test.zig", code);
    defer source.deinit();

    var diagnostics: std.ArrayList(Diagnostic) = .empty;
    defer {
        for (diagnostics.items) |*diag| {
            diag.deinit(alloc);
        }
        diagnostics.deinit(alloc);
    }

    try SentinelAllocRule.rule.checkFn(&source, alloc, &diagnostics);
    try testing.expectEqual(@as(usize, 0), diagnostics.items.len);
}

test "sentinel_alloc detects allocSentinel stored as non-sentinel" {
    const testing = std.testing;
    const alloc = testing.allocator;

    const code: [:0]const u8 =
        \\const std = @import("std");
        \\fn foo(allocator: std.mem.Allocator) void {
        \\    const s: []u8 = allocator.allocSentinel(u8, 10, 0) catch return;
        \\    _ = s;
        \\}
    ;

    var source = Source.init(alloc, "test.zig", code);
    defer source.deinit();

    var diagnostics: std.ArrayList(Diagnostic) = .empty;
    defer {
        for (diagnostics.items) |*diag| {
            diag.deinit(alloc);
        }
        diagnostics.deinit(alloc);
    }

    try SentinelAllocRule.rule.checkFn(&source, alloc, &diagnostics);
    try testing.expectEqual(@as(usize, 1), diagnostics.items.len);
    try testing.expect(std.mem.indexOf(u8, diagnostics.items[0].message, "allocSentinel") != null);
}
