const std = @import("std");
const import_resolver = @import("import_resolver.zig");
const type_exprs = @import("type_exprs.zig");
const ResolutionStack = @import("../resolution_stack.zig").ResolutionStack;
const TypeContext = @import("../type_context.zig").TypeContext;
const TypeInfo = @import("../types.zig").TypeInfo;

pub const ResolvedType = struct {
    file_index: usize,
    type_name: ?[]const u8 = null,
};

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

/// Memoized results of `ProjectTypeResolver`, shared by every resolver of one
/// project pass. Every result depends only on the file and the node or name it
/// is asked about, so each is computed once. Without the memo, the project-wide
/// `unused-decl` pass resolved the same receivers again for each declaration,
/// and each reference resolved every earlier binding with its name.
pub const ProjectTypeCache = struct {
    arena: std.heap.ArenaAllocator,
    per_file: []PerFile,
    /// The questions that the resolvers are answering. One that leads back to itself is
    /// unknown, and the memo keeps what the questions inside the cycle got from that.
    open_questions: OpenQuestions = .{},

    pub const Error = std.mem.Allocator.Error;

    const OpenQuestions = ResolutionStack(Question, 256);

    const Question = struct {
        file_index: usize,
        node: usize,
        asks_for: enum { type_of_value, denoted_type },
    };

    const Binding = struct {
        /// Byte offset of the name token; bindings are compared by position only.
        start: usize,
        name_token: std.zig.Ast.TokenIndex,
        kind: union(enum) {
            var_decl: u32,
            param_type: u32,
        },
    };

    const PerFile = struct {
        expr_types: std.AutoHashMapUnmanaged(u32, ?ResolvedType) = .empty,
        type_node_types: std.AutoHashMapUnmanaged(u32, ?ResolvedType) = .empty,
        binding_types: std.AutoHashMapUnmanaged(std.zig.Ast.TokenIndex, ?ResolvedType) = .empty,
        named_decl_types: std.StringHashMapUnmanaged(?ResolvedType) = .empty,
        /// Variable and parameter bindings of the file by name, sorted by `start`;
        /// null until the file is first asked about a binding.
        bindings_by_name: ?std.StringHashMapUnmanaged([]const Binding) = null,
    };

    /// The files of the resolvers that use the cache must outlive it.
    pub fn init(allocator: std.mem.Allocator, file_count: usize) Error!ProjectTypeCache {
        var arena = std.heap.ArenaAllocator.init(allocator);
        errdefer arena.deinit();
        const per_file = try arena.allocator().alloc(PerFile, file_count);
        @memset(per_file, .{});
        return .{ .arena = arena, .per_file = per_file };
    }

    pub fn deinit(self: *ProjectTypeCache) void {
        self.arena.deinit();
    }
};

pub const ProjectTypeResolver = struct {
    files: []const import_resolver.File,
    /// Indexes the paths of `files` in the same order.
    lookup: *const import_resolver.FileLookup,
    file_index: usize,
    cache: *ProjectTypeCache,

    pub const Error = ProjectTypeCache.Error;
    const Binding = ProjectTypeCache.Binding;

    fn currentFile(self: ProjectTypeResolver) import_resolver.File {
        return self.files[self.file_index];
    }

    fn forFile(self: ProjectTypeResolver, file_index: usize) ProjectTypeResolver {
        return .{ .files = self.files, .lookup = self.lookup, .file_index = file_index, .cache = self.cache };
    }

    fn perFile(self: ProjectTypeResolver) *ProjectTypeCache.PerFile {
        return &self.cache.per_file[self.file_index];
    }

    fn arena(self: ProjectTypeResolver) std.mem.Allocator {
        return self.cache.arena.allocator();
    }

    pub fn resolveExprType(self: ProjectTypeResolver, node: usize) Error!?ResolvedType {
        const tags = self.currentFile().tree.nodes.items(.tag);
        if (node >= tags.len) return null;

        // Most expressions that the pass asks about are identifiers. One costs a
        // few memoized lookups, so a memo entry per identifier node would only
        // add memory.
        if (tags[node] == .identifier) return self.computeExprType(node);

        const key: u32 = @intCast(node);
        if (self.perFile().expr_types.get(key)) |cached| return cached;
        const resolved = try self.computeExprType(node);
        // Resolution may have grown the map, so insert only now.
        try self.perFile().expr_types.put(self.arena(), key, resolved);
        return resolved;
    }

    fn computeExprType(self: ProjectTypeResolver, node: usize) Error!?ResolvedType {
        var frame: ProjectTypeCache.OpenQuestions.Frame = undefined;
        const question: ProjectTypeCache.Question = .{ .file_index = self.file_index, .node = node, .asks_for = .type_of_value };
        if (!self.cache.open_questions.enter(&frame, question)) return null;
        defer self.cache.open_questions.leave(&frame);

        const tree = self.currentFile().tree;
        const tags = tree.nodes.items(.tag);

        switch (tags[node]) {
            .identifier => {
                const name = import_resolver.identifierName(tree, node) orelse return null;
                return self.resolveNameType(name, node);
            },
            .field_access => {
                const datas = tree.nodes.items(.data);
                const field_access = datas[node].node_and_token;
                const lhs = @intFromEnum(field_access[0]);
                const member_name = import_resolver.normalizeIdentifier(tree.tokenSlice(field_access[1]));
                const base_type = try self.resolveExprType(lhs) orelse return null;
                return self.resolveMemberType(base_type, member_name);
            },
            .call,
            .call_comma,
            .call_one,
            .call_one_comma,
            => return self.resolveCallType(@intCast(node)),
            .struct_init,
            .struct_init_comma,
            .struct_init_one,
            .struct_init_one_comma,
            .struct_init_dot,
            .struct_init_dot_comma,
            .struct_init_dot_two,
            .struct_init_dot_two_comma,
            => return self.resolveStructInitType(@intCast(node)),
            .builtin_call,
            .builtin_call_comma,
            .builtin_call_two,
            .builtin_call_two_comma,
            => return self.resolveBuiltinType(@intCast(node)),
            else => return null,
        }
    }

    pub fn resolveTypeNode(self: ProjectTypeResolver, node: usize) Error!?ResolvedType {
        const tags = self.currentFile().tree.nodes.items(.tag);
        if (node >= tags.len) return null;

        if (tags[node] == .identifier) return self.computeTypeNode(node);

        const key: u32 = @intCast(node);
        if (self.perFile().type_node_types.get(key)) |cached| return cached;
        const resolved = try self.computeTypeNode(node);
        try self.perFile().type_node_types.put(self.arena(), key, resolved);
        return resolved;
    }

    fn computeTypeNode(self: ProjectTypeResolver, node: usize) Error!?ResolvedType {
        var frame: ProjectTypeCache.OpenQuestions.Frame = undefined;
        const question: ProjectTypeCache.Question = .{ .file_index = self.file_index, .node = node, .asks_for = .denoted_type };
        if (!self.cache.open_questions.enter(&frame, question)) return null;
        defer self.cache.open_questions.leave(&frame);

        const tree = self.currentFile().tree;
        const tags = tree.nodes.items(.tag);

        switch (tags[node]) {
            .identifier => {
                const name = import_resolver.identifierName(tree, node) orelse return null;
                return self.resolveNameType(name, node);
            },
            .field_access => {
                const datas = tree.nodes.items(.data);
                const field_access = datas[node].node_and_token;
                const lhs = @intFromEnum(field_access[0]);
                const member_name = import_resolver.normalizeIdentifier(tree.tokenSlice(field_access[1]));
                const base_type = try self.resolveTypeNode(lhs) orelse try self.resolveExprType(lhs) orelse return null;
                return self.resolveMemberType(base_type, member_name);
            },
            .ptr_type,
            .ptr_type_aligned,
            .ptr_type_bit_range,
            .ptr_type_sentinel,
            => {
                const ptr = tree.fullPtrType(@enumFromInt(node)) orelse return null;
                return self.resolveTypeNode(@intFromEnum(ptr.ast.child_type));
            },
            .optional_type => return self.resolveTypeNode(@intFromEnum(tree.nodes.items(.data)[node].node)),
            .error_union => return self.resolveTypeNode(@intFromEnum(tree.nodes.items(.data)[node].node_and_node[1])),
            .builtin_call,
            .builtin_call_comma,
            .builtin_call_two,
            .builtin_call_two_comma,
            => return self.resolveBuiltinType(@intCast(node)),
            else => return null,
        }
    }

    /// The file in which a declaration such as `const list: List = .init(gpa);`
    /// looks up `init`: the one whose root struct is the declared type.
    pub fn resultTypeFile(self: ProjectTypeResolver, full: std.zig.Ast.full.VarDecl) Error!?usize {
        const type_node = full.ast.type_node.unwrap() orelse return null;
        const expected_type = try self.resolveTypeNode(@intFromEnum(type_node)) orelse return null;
        if (expected_type.type_name != null) return null;
        return expected_type.file_index;
    }

    fn resolveNameType(self: ProjectTypeResolver, name: []const u8, reference_node: usize) Error!?ResolvedType {
        if (try self.resolveNearestBindingType(name, reference_node)) |resolved| return resolved;
        if (try self.resolveNamedDeclType(self.file_index, name)) |resolved| return resolved;
        if (std.mem.eql(u8, name, import_resolver.fileStem(self.currentFile().path))) {
            return .{ .file_index = self.file_index };
        }
        return null;
    }

    /// The type of the binding named `name` that starts last at or before the
    /// reference, among those whose type resolves. Scopes are not considered.
    fn resolveNearestBindingType(self: ProjectTypeResolver, name: []const u8, reference_node: usize) Error!?ResolvedType {
        const tree = self.currentFile().tree;
        const reference_start = import_resolver.nodeStart(tree, reference_node) orelse return null;

        const bindings_by_name = try self.bindingsByName();
        const bindings = bindings_by_name.get(name) orelse return null;

        var index = bindingsStartingAtOrBefore(bindings, reference_start);
        while (index > 0) {
            index -= 1;
            if (try self.resolveBindingType(bindings[index])) |resolved| return resolved;
        }
        return null;
    }

    /// Number of leading `bindings` whose `start` is at most `position`.
    fn bindingsStartingAtOrBefore(bindings: []const Binding, position: usize) usize {
        var low: usize = 0;
        var high: usize = bindings.len;
        while (low < high) {
            const middle = low + (high - low) / 2;
            if (bindings[middle].start <= position) low = middle + 1 else high = middle;
        }
        return low;
    }

    fn resolveBindingType(self: ProjectTypeResolver, binding: Binding) Error!?ResolvedType {
        if (self.perFile().binding_types.get(binding.name_token)) |cached| return cached;

        const tree = self.currentFile().tree;
        const resolved = switch (binding.kind) {
            .var_decl => |node| blk: {
                const full = tree.fullVarDecl(@enumFromInt(node)) orelse break :blk null;
                const name = import_resolver.normalizeIdentifier(tree.tokenSlice(binding.name_token));
                break :blk try self.resolveVarDeclType(full, node, name);
            },
            .param_type => |node| try self.resolveTypeNode(node),
        };
        try self.perFile().binding_types.put(self.arena(), binding.name_token, resolved);
        return resolved;
    }

    fn bindingsByName(self: ProjectTypeResolver) Error!*const std.StringHashMapUnmanaged([]const Binding) {
        const per_file = self.perFile();
        if (per_file.bindings_by_name == null) per_file.bindings_by_name = try self.collectBindings();
        return &per_file.bindings_by_name.?;
    }

    /// Every variable declaration and every named function or function-type
    /// parameter of the file, grouped by name.
    fn collectBindings(self: ProjectTypeResolver) Error!std.StringHashMapUnmanaged([]const Binding) {
        const allocator = self.arena();
        const tree = self.currentFile().tree;
        const tags = tree.nodes.items(.tag);
        const token_starts = tree.tokens.items(.start);

        var lists: std.StringHashMapUnmanaged(std.ArrayList(Binding)) = .empty;

        for (tags, 0..) |tag, node_index| {
            switch (tag) {
                .simple_var_decl,
                .aligned_var_decl,
                .global_var_decl,
                .local_var_decl,
                => {
                    const full = tree.fullVarDecl(@enumFromInt(node_index)) orelse continue;
                    const name_token = full.ast.mut_token + 1;
                    if (name_token >= tree.tokens.len or tree.tokenTag(name_token) != .identifier) continue;
                    try appendBinding(allocator, &lists, tree, .{
                        .start = token_starts[name_token],
                        .name_token = name_token,
                        .kind = .{ .var_decl = @intCast(node_index) },
                    });
                },
                // A `fn_decl` is not listed: its prototype is a node of its own.
                .fn_proto,
                .fn_proto_simple,
                .fn_proto_one,
                .fn_proto_multi,
                => {
                    var buffer: [1]std.zig.Ast.Node.Index = undefined;
                    const proto = switch (tag) {
                        .fn_proto => tree.fnProto(@enumFromInt(node_index)),
                        .fn_proto_simple => tree.fnProtoSimple(&buffer, @enumFromInt(node_index)),
                        .fn_proto_one => tree.fnProtoOne(&buffer, @enumFromInt(node_index)),
                        .fn_proto_multi => tree.fnProtoMulti(@enumFromInt(node_index)),
                        else => unreachable,
                    };
                    for (proto.ast.params) |param_node| {
                        const param_index = @intFromEnum(param_node);
                        if (param_index >= tags.len) continue;

                        if (import_resolver.isVarDeclTag(tags[param_index])) {
                            const full = tree.fullVarDecl(param_node) orelse continue;
                            const name_token = full.ast.mut_token + 1;
                            if (name_token >= tree.tokens.len or tree.tokenTag(name_token) != .identifier) continue;
                            try appendBinding(allocator, &lists, tree, .{
                                .start = token_starts[name_token],
                                .name_token = name_token,
                                .kind = .{ .var_decl = @intCast(param_index) },
                            });
                            continue;
                        }

                        const name_token = import_resolver.paramNameTokenBeforeType(tree, param_index) orelse continue;
                        try appendBinding(allocator, &lists, tree, .{
                            .start = token_starts[name_token],
                            .name_token = @intCast(name_token),
                            .kind = .{ .param_type = @intCast(param_index) },
                        });
                    }
                },
                else => {},
            }
        }

        var bindings_by_name: std.StringHashMapUnmanaged([]const Binding) = .empty;
        try bindings_by_name.ensureTotalCapacity(allocator, lists.count());
        var entries = lists.iterator();
        while (entries.next()) |entry| {
            const items = entry.value_ptr.items;
            std.mem.sort(Binding, items, {}, bindingStartLessThan);
            bindings_by_name.putAssumeCapacity(entry.key_ptr.*, items);
        }
        return bindings_by_name;
    }

    fn appendBinding(
        allocator: std.mem.Allocator,
        lists: *std.StringHashMapUnmanaged(std.ArrayList(Binding)),
        tree: *const std.zig.Ast,
        binding: Binding,
    ) Error!void {
        const name = import_resolver.normalizeIdentifier(tree.tokenSlice(binding.name_token));
        const entry = try lists.getOrPut(allocator, name);
        if (!entry.found_existing) entry.value_ptr.* = .empty;
        try entry.value_ptr.append(allocator, binding);
    }

    fn bindingStartLessThan(_: void, a: Binding, b: Binding) bool {
        return a.start < b.start;
    }

    fn resolveVarDeclType(
        self: ProjectTypeResolver,
        full: std.zig.Ast.full.VarDecl,
        node_index: usize,
        decl_name: []const u8,
    ) Error!?ResolvedType {
        if (full.ast.type_node.unwrap()) |type_node| {
            if (try self.resolveTypeNode(@intFromEnum(type_node))) |resolved| return resolved;
        }

        const init_node = full.ast.init_node.unwrap() orelse return null;
        const init_index = @intFromEnum(init_node);
        const tree = self.currentFile().tree;
        const tags = tree.nodes.items(.tag);
        if (init_index >= tags.len) return null;
        if (import_resolver.isBuiltinCallTag(tags[init_index])) {
            return self.resolveBuiltinType(@intCast(init_index));
        }
        if (isContainerTag(tags[init_index])) {
            return .{ .file_index = self.file_index, .type_name = decl_name };
        }
        switch (tags[init_index]) {
            // `const Window = flate.Window;` names a type or a file, and a value has the type of
            // the one that it is a copy of.
            .identifier, .field_access => return try self.resolveTypeNode(init_index) orelse try self.resolveExprType(init_index),
            else => {},
        }
        if (isRootDeclNode(tree, node_index)) return null;
        return self.resolveInitializerType(init_index);
    }

    fn resolveInitializerType(self: ProjectTypeResolver, initializer: usize) Error!?ResolvedType {
        const tree = self.currentFile().tree;
        const tags = tree.nodes.items(.tag);
        const node = withoutValueWrappers(tree, initializer) orelse return null;

        return switch (tags[node]) {
            .call, .call_comma, .call_one, .call_one_comma => self.resolveCallType(@intCast(node)),
            .struct_init,
            .struct_init_comma,
            .struct_init_one,
            .struct_init_one_comma,
            .struct_init_dot,
            .struct_init_dot_comma,
            .struct_init_dot_two,
            .struct_init_dot_two_comma,
            => self.resolveStructInitType(@intCast(node)),
            .builtin_call,
            .builtin_call_comma,
            .builtin_call_two,
            .builtin_call_two_comma,
            => self.resolveBuiltinType(@intCast(node)),
            else => null,
        };
    }

    fn resolveCallType(self: ProjectTypeResolver, node: u32) Error!?ResolvedType {
        const tree = self.currentFile().tree;
        const tags = tree.nodes.items(.tag);
        if (node >= tags.len) return null;

        var buffer: [1]std.zig.Ast.Node.Index = undefined;
        const call = tree.fullCall(&buffer, @enumFromInt(node)) orelse return null;
        const callee = @intFromEnum(call.ast.fn_expr);
        if (callee >= tags.len) return null;
        if (tags[callee] == .field_access) {
            const lhs = @intFromEnum(tree.nodes.items(.data)[callee].node_and_token[0]);
            return try self.resolveTypeNode(lhs) orelse try self.resolveExprType(lhs);
        }
        return null;
    }

    fn resolveStructInitType(self: ProjectTypeResolver, node: u32) Error!?ResolvedType {
        const tree = self.currentFile().tree;
        var buffer: [2]std.zig.Ast.Node.Index = undefined;
        const init = tree.fullStructInit(&buffer, @enumFromInt(node)) orelse return null;
        const type_node = init.ast.type_expr.unwrap() orelse return null;
        return self.resolveTypeNode(@intFromEnum(type_node));
    }

    fn resolveBuiltinType(self: ProjectTypeResolver, node: u32) Error!?ResolvedType {
        const tree = self.currentFile().tree;
        if (import_resolver.importPathFromBuiltinCall(tree, node)) |import_path| {
            if (self.lookup.resolveImport(self.currentFile().path, import_path)) |file_index| {
                return .{ .file_index = file_index };
            }
        }
        if (isThisBuiltinCall(tree, node)) {
            return .{ .file_index = self.file_index };
        }
        return null;
    }

    fn resolveMemberType(self: ProjectTypeResolver, base_type: ResolvedType, member_name: []const u8) Error!?ResolvedType {
        const member_resolver = self.forFile(base_type.file_index);
        if (try member_resolver.resolveNamedDeclType(base_type.file_index, member_name)) |resolved| return resolved;
        return member_resolver.resolveFieldType(base_type, member_name);
    }

    fn resolveNamedDeclType(self: ProjectTypeResolver, file_index: usize, name: []const u8) Error!?ResolvedType {
        const nested_resolver = self.forFile(file_index);
        const per_file = nested_resolver.perFile();
        if (per_file.named_decl_types.get(name)) |cached| return cached;
        const resolved = try nested_resolver.computeNamedDeclType(name);
        try per_file.named_decl_types.put(self.arena(), name, resolved);
        return resolved;
    }

    fn computeNamedDeclType(self: ProjectTypeResolver, name: []const u8) Error!?ResolvedType {
        const tree = self.currentFile().tree;
        const tags = tree.nodes.items(.tag);

        for (tree.rootDecls()) |decl_idx| {
            const node_index = @intFromEnum(decl_idx);
            if (node_index >= tags.len or !import_resolver.isVarDeclTag(tags[node_index])) continue;
            const full = tree.fullVarDecl(decl_idx) orelse continue;
            const name_token = full.ast.mut_token + 1;
            if (name_token >= tree.tokens.len or tree.tokenTag(name_token) != .identifier) continue;
            const decl_name = import_resolver.normalizeIdentifier(tree.tokenSlice(name_token));
            if (!std.mem.eql(u8, decl_name, name)) continue;

            if (try self.resolveVarDeclType(full, node_index, decl_name)) |resolved| return resolved;
        }
        return null;
    }

    /// The declaration of the container that the type denotes; 0 for the struct that a file is.
    /// Null when the name of the type does not lead to one.
    pub fn containerNode(self: ProjectTypeResolver, resolved: ResolvedType) ?u32 {
        const name = resolved.type_name orelse return 0;
        return self.findNamedContainerNode(resolved.file_index, name);
    }

    fn resolveFieldType(self: ProjectTypeResolver, base_type: ResolvedType, field_name: []const u8) Error!?ResolvedType {
        if (base_type.type_name) |container_name| {
            if (self.findNamedContainerNode(base_type.file_index, container_name)) |container_node| {
                return self.resolveContainerFieldType(base_type.file_index, container_node, field_name);
            }
        }
        return self.resolveRootFieldType(base_type.file_index, field_name);
    }

    fn findNamedContainerNode(self: ProjectTypeResolver, file_index: usize, name: []const u8) ?u32 {
        const file = self.files[file_index];
        const tree = file.tree;
        const tags = tree.nodes.items(.tag);

        for (tree.rootDecls()) |decl_idx| {
            const node_index = @intFromEnum(decl_idx);
            if (node_index >= tags.len or !import_resolver.isVarDeclTag(tags[node_index])) continue;
            const full = tree.fullVarDecl(decl_idx) orelse continue;
            const name_token = full.ast.mut_token + 1;
            if (name_token >= tree.tokens.len or tree.tokenTag(name_token) != .identifier) continue;
            if (!std.mem.eql(u8, import_resolver.normalizeIdentifier(tree.tokenSlice(name_token)), name)) continue;
            const init_node = full.ast.init_node.unwrap() orelse continue;
            const init_index = @intFromEnum(init_node);
            if (init_index < tags.len and isContainerTag(tags[init_index])) return @intCast(init_index);
        }
        return null;
    }

    fn resolveRootFieldType(self: ProjectTypeResolver, file_index: usize, field_name: []const u8) Error!?ResolvedType {
        const file = self.files[file_index];
        const tree = file.tree;
        const tags = tree.nodes.items(.tag);

        for (tree.rootDecls()) |decl_idx| {
            const node_index = @intFromEnum(decl_idx);
            if (node_index >= tags.len) continue;
            switch (tags[node_index]) {
                .container_field,
                .container_field_init,
                .container_field_align,
                => if (try self.resolveContainerFieldNodeType(file_index, @intCast(node_index), field_name)) |resolved| return resolved,
                else => {},
            }
        }
        return null;
    }

    fn resolveContainerFieldType(self: ProjectTypeResolver, file_index: usize, container_node: u32, field_name: []const u8) Error!?ResolvedType {
        const file = self.files[file_index];
        const tree = file.tree;

        var buffer: [2]std.zig.Ast.Node.Index = undefined;
        const container = tree.fullContainerDecl(&buffer, @enumFromInt(container_node)) orelse return null;
        for (container.ast.members) |member_node| {
            const member = @intFromEnum(member_node);
            if (try self.resolveContainerFieldNodeType(file_index, @intCast(member), field_name)) |resolved| return resolved;
        }
        return null;
    }

    fn resolveContainerFieldNodeType(self: ProjectTypeResolver, file_index: usize, node: u32, field_name: []const u8) Error!?ResolvedType {
        const file = self.files[file_index];
        const tree = file.tree;
        const tags = tree.nodes.items(.tag);
        if (node >= tags.len) return null;

        const field = tree.fullContainerField(@enumFromInt(node)) orelse return null;
        if (field.ast.tuple_like) return null;
        const name_token = field.ast.main_token;
        if (name_token >= tree.tokens.len or tree.tokenTag(name_token) != .identifier) return null;
        if (!std.mem.eql(u8, import_resolver.normalizeIdentifier(tree.tokenSlice(name_token)), field_name)) return null;

        const nested_resolver = self.forFile(file_index);
        // The parser takes a field without a type for a tuple field.
        return nested_resolver.resolveTypeNode(@intFromEnum(field.ast.type_expr.unwrap() orelse return null));
    }
};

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

/// The method an initializer calls on its result location type, such as
/// `init` in `const list: List = try .init(allocator);`.
pub fn implicitResultMethodName(tree: *const std.zig.Ast, initializer: usize) ?[]const u8 {
    const tags = tree.nodes.items(.tag);
    var node = withoutValueWrappers(tree, initializer) orelse return null;
    while (tags[node] == .@"catch") {
        node = withoutValueWrappers(tree, @intFromEnum(tree.nodes.items(.data)[node].node_and_node[0])) orelse return null;
    }

    return switch (tags[node]) {
        .call,
        .call_comma,
        .call_one,
        .call_one_comma,
        => {
            var buffer: [1]std.zig.Ast.Node.Index = undefined;
            const call = tree.fullCall(&buffer, @enumFromInt(node)) orelse return null;
            const callee = @intFromEnum(call.ast.fn_expr);
            if (callee >= tags.len or tags[callee] != .enum_literal) return null;

            const token = tree.nodes.items(.main_token)[callee];
            if (token >= tree.tokens.len) return null;
            return import_resolver.normalizeIdentifier(tree.tokenSlice(token));
        },
        else => null,
    };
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

test "project type resolver picks the nearest earlier binding whose type resolves" {
    const allocator = std.testing.allocator;
    const sources = [_][:0]const u8{
        \\const a = @import("a.zig");
        \\const b = @import("b.zig");
        \\const early = value.thing;
        \\fn first(value: *a) void {
        \\    _ = value.thing;
        \\}
        \\fn second(value: u32) void {
        \\    _ = value.thing;
        \\}
        \\fn third(value: *b) void {
        \\    _ = value.thing;
        \\}
        ,
        "pub const thing = 1;\n",
        "pub const thing = 2;\n",
    };
    const paths = [_][]const u8{ "main.zig", "a.zig", "b.zig" };

    var trees: [sources.len]std.zig.Ast = undefined;
    var parsed: usize = 0;
    defer for (trees[0..parsed]) |*tree| tree.deinit(allocator);
    var files: [sources.len]import_resolver.File = undefined;
    for (sources, paths, 0..) |source, path, index| {
        trees[index] = try @import("../compat.zig").parseAst(allocator, source);
        parsed += 1;
        files[index] = .{ .path = path, .tree = &trees[index] };
    }

    var lookup = try import_resolver.FileLookup.init(allocator, "/work", &paths);
    defer lookup.deinit();
    var cache = try ProjectTypeCache.init(allocator, files.len);
    defer cache.deinit();
    const resolver = ProjectTypeResolver{ .files = &files, .lookup = &lookup, .file_index = 0, .cache = &cache };

    var receiver_files: std.ArrayList(?usize) = .empty;
    defer receiver_files.deinit(allocator);
    const tree = &trees[0];
    for (tree.nodes.items(.tag), 0..) |tag, node| {
        if (tag != .field_access) continue;
        const receiver = @intFromEnum(tree.nodes.items(.data)[node].node_and_token[0]);
        const resolved = try resolver.resolveExprType(receiver);
        try receiver_files.append(allocator, if (resolved) |r| r.file_index else null);
    }

    // `early` precedes every binding; `second`'s `u32` does not resolve, so the
    // earlier `*a` parameter applies; bindings after a reference never apply.
    try std.testing.expectEqualSlices(?usize, &.{ null, 1, 1, 2 }, receiver_files.items);
}

test "nearest-binding search counts bindings that start at or before a position" {
    const Binding = ProjectTypeCache.Binding;
    const bindings = [_]Binding{
        .{ .start = 10, .name_token = 1, .kind = .{ .param_type = 1 } },
        .{ .start = 20, .name_token = 2, .kind = .{ .param_type = 2 } },
        .{ .start = 30, .name_token = 3, .kind = .{ .param_type = 3 } },
    };
    const count = ProjectTypeResolver.bindingsStartingAtOrBefore;
    try std.testing.expectEqual(@as(usize, 0), count(&.{}, 50));
    try std.testing.expectEqual(@as(usize, 0), count(&bindings, 9));
    try std.testing.expectEqual(@as(usize, 1), count(&bindings, 10));
    try std.testing.expectEqual(@as(usize, 2), count(&bindings, 29));
    try std.testing.expectEqual(@as(usize, 3), count(&bindings, 30));
    try std.testing.expectEqual(@as(usize, 3), count(&bindings, 1000));
}
