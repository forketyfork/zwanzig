const std = @import("std");
const ast_walk = @import("../../ast_walk.zig");
const ids = @import("../../ids.zig");
const Cfg = @import("../../cfg.zig").Cfg;
const control_flow = @import("../../analysis/control_flow.zig");
const call_utils = @import("../../analysis/call_utils.zig");
const carried_values = @import("../../semantic/carried_values.zig");
const views = @import("../../semantic/views.zig");

/// The declaration of a `const` or `var`.
pub const VarDeclInfo = struct {
    decl_node: u32,
    /// Declared at the top level of the file.
    is_top_level: bool,
};

pub const ConditionVar = struct {
    var_id: ids.VarId,
    sharing: Sharing,

    /// Whether other values have the same id.
    pub const Sharing = enum {
        none,
        /// The value is the pointee of a pointer or the payload of an optional, which has the id of
        /// its holder. Only one of the two can be a number or a bool.
        holder,
        /// The value is one of several that have the same id, such as an element of an array.
        others,
    };
};

/// The variable ids of the fields, elements and pointees that a function names, under the id of
/// each variable that holds them: `box.inner.value` puts the ids of `box.inner` and
/// `box.inner.value` under `box`, and the id of `box.inner.value` under `box.inner`. The id of a
/// field is a hash of the id of its base and its name, so this is the only way from a variable to
/// its fields.
pub const FieldVars = struct {
    by_holder: std.AutoHashMapUnmanaged(ids.VarId, std.ArrayList(ids.VarId)) = .empty,

    pub fn deinit(self: *FieldVars, allocator: std.mem.Allocator) void {
        var lists = self.by_holder.valueIterator();
        while (lists.next()) |list| list.deinit(allocator);
        self.by_holder.deinit(allocator);
    }

    pub fn of(self: *const FieldVars, holder: ids.VarId) []const ids.VarId {
        const list = self.by_holder.getPtr(holder) orelse return &.{};
        return list.items;
    }

    fn add(self: *FieldVars, allocator: std.mem.Allocator, holder: ids.VarId, field_var: ids.VarId) !void {
        const entry = try self.by_holder.getOrPut(allocator, holder);
        if (!entry.found_existing) entry.value_ptr.* = .empty;
        if (std.mem.indexOfScalar(ids.VarId, entry.value_ptr.items, field_var) != null) return;
        try entry.value_ptr.append(allocator, field_var);
    }
};

/// The expression that `node` is read from: `box` for `box.value`, `box.*`, `box[i]` and `(box)`.
pub fn innerExpr(tree: *const std.zig.Ast, node: u32) ?u32 {
    const datas = tree.nodes.items(.data);
    return switch (tree.nodes.items(.tag)[node]) {
        .field_access, .grouped_expression, .unwrap_optional => @intFromEnum(datas[node].node_and_token[0]),
        .deref, .address_of, .@"try" => @intFromEnum(datas[node].node),
        .array_access => @intFromEnum(datas[node].node_and_node[0]),
        .slice, .slice_open, .slice_sentinel => @intFromEnum((tree.fullSlice(@enumFromInt(node)) orelse return null).ast.sliced),
        else => null,
    };
}

pub fn mixin(comptime _Engine: type) type {
    return struct {
        /// The fields that the function of `current_cfg` names, by the variable that holds them.
        /// Null when the engine has no source or the graph is not that of a function.
        pub fn fieldVarsOf(self: *_Engine, current_cfg: *const Cfg) error{OutOfMemory}!?*const FieldVars {
            const fn_node = current_cfg.fn_ast_node orelse return null;
            if (self.field_vars.getPtr(fn_node)) |field_vars| return field_vars;
            const src = self.source orelse return null;
            const tree = src.ast() catch return null;

            const Collector = struct {
                engine: *_Engine,
                cfg: *const Cfg,
                field_vars: FieldVars = .{},
                stop: bool = false,

                pub fn visit(collector: *@This(), walked_tree: *const std.zig.Ast, node: u32, tag: std.zig.Ast.Node.Tag) error{OutOfMemory}!void {
                    switch (tag) {
                        .field_access => {
                            try collector.addHeld(walked_tree, node, resolveVarIdFromExpr(collector.engine, node, collector.cfg));
                            try collector.addHeld(walked_tree, node, resolveResourceVar(collector.engine, node, collector.cfg));
                        },
                        .array_access, .deref => try collector.addHeld(walked_tree, node, resolveResourceVar(collector.engine, node, collector.cfg)),
                        // The engine compares the rounds with the length, which the source does not name.
                        .@"for", .for_simple => {
                            const full_for = walked_tree.fullFor(@enumFromInt(node)) orelse return;
                            for (full_for.ast.inputs) |input| try collector.addLength(walked_tree, @intFromEnum(input));
                        },
                        else => {},
                    }
                }

                fn addLength(collector: *@This(), walked_tree: *const std.zig.Ast, input: u32) error{OutOfMemory}!void {
                    const length_var = switch (try _Engine.rounds.lengthOf(collector.engine, input, collector.cfg) orelse return) {
                        .known => return,
                        .variable => |var_id| var_id,
                    };
                    var holder_node: ?u32 = input;
                    while (holder_node) |holder| : (holder_node = innerExpr(walked_tree, holder)) {
                        const holder_var = resolveVarIdFromExpr(collector.engine, holder, collector.cfg) orelse continue;
                        try collector.field_vars.add(collector.engine.allocator, holder_var, length_var);
                    }
                }

                /// The next declaration of `i` in a loop makes `list[i]` and `list[i].name` parts of
                /// another element.
                fn addIndex(collector: *@This(), walked_tree: *const std.zig.Ast, node: u32, held_var: ids.VarId) error{OutOfMemory}!void {
                    if (walked_tree.nodeTag(@enumFromInt(node)) != .array_access) return;
                    const index = walked_tree.nodeData(@enumFromInt(node)).node_and_node[1];
                    const index_var = fixedIndexVar(collector.engine, @intFromEnum(index)) orelse return;
                    try collector.field_vars.add(collector.engine.allocator, index_var, held_var);
                }

                fn addHeld(collector: *@This(), walked_tree: *const std.zig.Ast, node: u32, held: ?ids.VarId) error{OutOfMemory}!void {
                    const held_var = held orelse return;
                    try collector.addIndex(walked_tree, node, held_var);
                    var holder_node = innerExpr(walked_tree, node);
                    while (holder_node) |holder| : (holder_node = innerExpr(walked_tree, holder)) {
                        try collector.addIndex(walked_tree, holder, held_var);
                        const holder_var = resolveResourceVar(collector.engine, holder, collector.cfg) orelse continue;
                        if (holder_var == held_var) continue;
                        try collector.field_vars.add(collector.engine.allocator, holder_var, held_var);
                    }
                }
            };

            var collector: Collector = .{ .engine = self, .cfg = current_cfg };
            errdefer collector.field_vars.deinit(self.allocator);
            try ast_walk.walk(Collector, tree, ids.astIndex(fn_node), &collector);
            try self.field_vars.put(fn_node, collector.field_vars);
            return self.field_vars.getPtr(fn_node);
        }

        pub fn resolveVarIdFromVarDecl(self: *_Engine, var_decl_node: u32) ?ids.VarId {
            const src = self.source orelse return null;
            const tree = src.ast() catch return null;
            const full = tree.fullVarDecl(@enumFromInt(var_decl_node)) orelse return null;
            const token_tags = tree.tokens.items(.tag);
            const name_token = full.ast.mut_token + 1;
            if (name_token >= token_tags.len or token_tags[name_token] != .identifier) return null;
            return ids.varId(name_token);
        }

        pub fn resolveVarIdFromIdentifier(self: *_Engine, identifier_node: u32, current_cfg: *const Cfg) ?ids.VarId {
            const src = self.source orelse return null;
            const tree = src.ast() catch return null;
            const tags = tree.nodes.items(.tag);
            const token_tags = tree.tokens.items(.tag);
            const main_tokens = tree.nodes.items(.main_token);

            if (identifier_node >= tags.len) return null;
            if (tags[identifier_node] != .identifier) return null;
            const token = main_tokens[identifier_node];
            if (token >= token_tags.len or token_tags[token] != .identifier) return null;

            _ = current_cfg;
            const bindings = src.bindings() catch return null;
            if (bindings.resolve(identifier_node)) |id| {
                return ids.varId(bindings.decl(id).name_token);
            }

            return ids.varId(token);
        }

        pub fn resolveDeclInfoFromIdentifier(self: *_Engine, identifier_node: u32, current_cfg: *const Cfg) ?VarDeclInfo {
            const src = self.source orelse return null;
            const tree = src.ast() catch return null;
            const tags = tree.nodes.items(.tag);

            if (identifier_node >= tags.len or tags[identifier_node] != .identifier) return null;

            _ = current_cfg;
            const bindings = src.bindings() catch return null;
            const id = bindings.resolve(identifier_node) orelse return null;
            const decl = bindings.decl(id);
            return switch (decl.kind) {
                .container_var, .local_var => .{ .decl_node = decl.node, .is_top_level = bindings.isRootVar(id) },
                .container_fn, .param, .capture => null,
            };
        }

        /// Resolve a variable ID from an expression node.
        /// This handles identifiers, grouped expressions, unwrap operations, etc.
        /// An identifier resolves through the bindings of the file, so a shadowed name gets the
        /// `VarId` of the declaration it refers to.
        pub fn resolveVarIdFromExpr(self: *_Engine, expr_node: u32, current_cfg: *const Cfg) ?ids.VarId {
            const src = self.source orelse return null;
            const tree = src.ast() catch return null;
            const tags = tree.nodes.items(.tag);
            const datas = tree.nodes.items(.data);

            if (expr_node >= tags.len) return null;
            return switch (tags[expr_node]) {
                .identifier => resolveVarIdFromIdentifier(self, expr_node, current_cfg),
                .grouped_expression, .unwrap_optional => blk: {
                    const data = datas[expr_node].node_and_token;
                    break :blk resolveVarIdFromExpr(self, @intFromEnum(data[0]), current_cfg);
                },
                .field_access => blk: {
                    // For field access like self.cache_dir, create a combined VarId
                    // from the base expression and a hash of the field name
                    const field_access_data = datas[expr_node].node_and_token;
                    const base_node = @intFromEnum(field_access_data[0]);
                    const field_token = field_access_data[1];

                    // Hash the field name (not token position) for consistent VarId across usages
                    const field_name = tree.tokenSlice(field_token);
                    const field_name_hash = hashFieldName(field_name);

                    // Recursively resolve the base (handles chained field access like a.b.c)
                    if (resolveVarIdFromExpr(self, base_node, current_cfg)) |base_var_id| {
                        // Combine base VarId and field name hash to create a unique ID for the field access
                        break :blk combineFieldAccessId(base_var_id, field_name_hash);
                    }
                    // If we can't resolve the base, use the field name hash alone as a fallback
                    break :blk combineFieldAccessId(ids.varId(0), field_name_hash);
                },
                .slice, .slice_open, .slice_sentinel => blk: {
                    const slice = tree.fullSlice(@enumFromInt(expr_node)) orelse break :blk null;
                    break :blk resolveVarIdFromExpr(self, @intFromEnum(slice.ast.sliced), current_cfg);
                },
                .array_access => blk: {
                    const pair = datas[expr_node].node_and_node;
                    break :blk resolveVarIdFromExpr(self, @intFromEnum(pair[0]), current_cfg);
                },
                .address_of, .deref, .@"try" => blk: {
                    const child = datas[expr_node].node;
                    break :blk resolveVarIdFromExpr(self, @intFromEnum(child), current_cfg);
                },
                .@"catch" => blk: {
                    const pair = datas[expr_node].node_and_node;
                    if (resolveVarIdFromExpr(self, @intFromEnum(pair[0]), current_cfg)) |var_id| {
                        break :blk var_id;
                    }
                    break :blk resolveVarIdFromExpr(self, @intFromEnum(pair[1]), current_cfg);
                },
                else => null,
            };
        }

        /// The id of the resource that an expression names. Unlike `resolveVarIdFromExpr`, this tells
        /// an element (`list[0]`) and a pointee (`p.*`) apart from the slice or the pointer that
        /// leads to it, because each of them can be a resource of its own. A slice of a slice
        /// (`list[0..n]`) names the memory of its operand. Null when the source does not say which
        /// resource it is: `list[i]`, or a field of the result of a call.
        pub fn resolveResourceVar(self: *_Engine, expr_node: u32, current_cfg: *const Cfg) ?ids.VarId {
            const src = self.source orelse return null;
            const tree = src.ast() catch return null;
            const datas = tree.nodes.items(.data);

            switch (tree.nodes.items(.tag)[expr_node]) {
                .identifier => {
                    // `null` and `undefined` are identifiers in the tree, and no resource. Otherwise,
                    // `x = null;` would make `x` a name of what an earlier `x = null;` stood for.
                    const word = std.meta.stringToEnum(enum { null, undefined, true, false }, tree.tokenSlice(tree.nodeMainToken(@enumFromInt(expr_node))));
                    return if (word == null) resolveVarIdFromIdentifier(self, expr_node, current_cfg) else null;
                },
                .grouped_expression, .unwrap_optional, .address_of, .@"try", .slice, .slice_open, .slice_sentinel => {
                    return resolveResourceVar(self, innerExpr(tree, expr_node) orelse return null, current_cfg);
                },
                .builtin_call, .builtin_call_comma, .builtin_call_two, .builtin_call_two_comma => {
                    const file = src.semantics() catch return null;
                    const operand = carried_values.pointerCastOperand(file.expr(expr_node)) orelse return null;
                    return resolveResourceVar(self, operand.node, current_cfg);
                },
                .call, .call_comma, .call_one, .call_one_comma => {
                    // `std.mem.bytesAsValue(T, bytes)` is the memory of `bytes`.
                    const file = src.semantics() catch return null;
                    const call = file.expr(expr_node);
                    const view = views.stdView(call) orelse return null;
                    if (view.path.len < 2 or !std.mem.eql(u8, view.path[0], "mem") or view.param_indices.len != 1) return null;
                    const viewed = call_utils.callParam(tree, expr_node, view.param_indices[0]) orelse return null;
                    return resolveResourceVar(self, viewed, current_cfg);
                },
                .@"catch", .@"orelse" => {
                    const value, const other = datas[expr_node].node_and_node;
                    if (!control_flow.neverYieldsValue(tree, @intFromEnum(other))) return null;
                    return resolveResourceVar(self, @intFromEnum(value), current_cfg);
                },
                .field_access => {
                    const base, const name_token = datas[expr_node].node_and_token;
                    // `p.*.name` is `p.name`.
                    const holder = if (tree.nodeTag(base) == .deref) tree.nodeData(base).node else base;
                    const holder_var = resolveResourceVar(self, @intFromEnum(holder), current_cfg) orelse return null;
                    const name = tree.tokenSlice(name_token);
                    if (std.mem.eql(u8, name, "ptr")) {
                        // `slice.ptr` is the memory of the slice, `node.ptr` a field like others.
                        const holder_type = (src.semantics() catch return null).expr(@intFromEnum(holder)).declaredType() orelse return null;
                        if (holder_type.shape() == .slice) return holder_var;
                    }
                    return combineFieldAccessId(holder_var, hashFieldName(name));
                },
                .deref => {
                    const pointer_var = resolveResourceVar(self, @intFromEnum(datas[expr_node].node), current_cfg) orelse return null;
                    return combineFieldAccessId(pointer_var, hashFieldName(".*"));
                },
                .array_access => {
                    const list, const index = datas[expr_node].node_and_node;
                    // `list[1..][0]` is not `list[0]`.
                    if (tree.fullSlice(list) != null) return null;
                    const list_var = resolveResourceVar(self, @intFromEnum(list), current_cfg) orelse return null;
                    if (tree.nodeTag(index) == .number_literal) {
                        return combineFieldAccessId(list_var, hashFieldName(tree.tokenSlice(tree.nodeMainToken(index))));
                    }
                    return combineFieldAccessId(list_var, @intFromEnum(fixedIndexVar(self, @intFromEnum(index)) orelse return null));
                },
                else => return null,
            }
        }

        /// True for the name of a variable of a container, also of a `struct` inside a function.
        /// Such a variable has static storage.
        pub fn isStaticVar(self: *_Engine, identifier_node: u32) bool {
            const src = self.source orelse return false;
            const bindings = src.bindings() catch return false;
            const id = bindings.resolve(identifier_node) orelse return false;
            return bindings.decl(id).kind == .container_var;
        }

        /// The variable that an index expression reads, when it keeps its value for as long as it is
        /// declared: a parameter or a local `const`.
        fn fixedIndexVar(self: *_Engine, index_node: u32) ?ids.VarId {
            const src = self.source orelse return null;
            const tree = src.ast() catch return null;
            if (tree.nodeTag(@enumFromInt(index_node)) != .identifier) return null;
            const bindings = src.bindings() catch return null;
            const decl = bindings.decl(bindings.resolve(index_node) orelse return null);
            switch (decl.kind) {
                .param => {},
                .local_var => {
                    const full = tree.fullVarDecl(@enumFromInt(decl.node)) orelse return null;
                    if (tree.tokenTag(full.ast.mut_token) != .keyword_const) return null;
                },
                .container_var, .container_fn, .capture => return null,
            }
            return ids.varId(decl.name_token);
        }

        /// The variable that a condition on `expr_node` is about. An element, a pointee and a
        /// payload have the id of their container, so what holds for `a[i]` need not hold for
        /// another value with the same id. Null for an expression that is not a variable, or that
        /// can have one of several values, such as `a catch b`.
        pub fn resolveConditionVar(self: *_Engine, expr_node: u32, current_cfg: *const Cfg) error{OutOfMemory}!?ConditionVar {
            const src = self.source orelse return null;
            const tree = try src.ast();
            const datas = tree.nodes.items(.data);

            var sharing: ConditionVar.Sharing = .none;
            var current = expr_node;
            while (true) {
                current = switch (tree.nodes.items(.tag)[current]) {
                    .identifier => break,
                    .grouped_expression => @intFromEnum(datas[current].node_and_token[0]),
                    .field_access => blk: {
                        // The field of a pointee or of a payload has an id of its own.
                        var base: u32 = @intFromEnum(datas[current].node_and_token[0]);
                        while (true) {
                            base = switch (tree.nodes.items(.tag)[base]) {
                                .deref => @intFromEnum(datas[base].node),
                                .unwrap_optional, .grouped_expression => @intFromEnum(datas[base].node_and_token[0]),
                                else => break :blk base,
                            };
                        }
                    },
                    .unwrap_optional => blk: {
                        if (sharing == .none) sharing = .holder;
                        break :blk @intFromEnum(datas[current].node_and_token[0]);
                    },
                    .deref => blk: {
                        if (sharing == .none) sharing = .holder;
                        break :blk @intFromEnum(datas[current].node);
                    },
                    .address_of, .@"try" => blk: {
                        sharing = .others;
                        break :blk @intFromEnum(datas[current].node);
                    },
                    .array_access => blk: {
                        sharing = .others;
                        break :blk @intFromEnum(datas[current].node_and_node[0]);
                    },
                    .slice, .slice_open, .slice_sentinel => blk: {
                        sharing = .others;
                        const slice = tree.fullSlice(@enumFromInt(current)) orelse unreachable;
                        break :blk @intFromEnum(slice.ast.sliced);
                    },
                    else => {
                        // The field of a call result, as in `next().value`, has an id that every
                        // field of that name on any call result shares.
                        if (current == expr_node) return null;
                        sharing = .others;
                        break;
                    },
                };
            }
            const var_id = resolveVarIdFromExpr(self, expr_node, current_cfg) orelse return null;
            return .{ .var_id = var_id, .sharing = sharing };
        }

        /// The variable whose known value and path conditions an assignment to `target_node` voids.
        /// `resolveVarIdFromExpr` gives an element and a pointee the id of their container, so a
        /// write to `a[i]` or `p.*` voids what is known under the id of `a` or `p`. A write through
        /// `.?`, as in `x.? = v` or `x.?.* = v`, gives null: it leaves `x` itself not null.
        pub fn resolveAssignedVarId(self: *_Engine, target_node: u32, current_cfg: *const Cfg) ?ids.VarId {
            const src = self.source orelse return null;
            const tree = src.ast() catch return null;
            const tags = tree.nodes.items(.tag);
            const datas = tree.nodes.items(.data);

            if (target_node >= tags.len) return null;
            return switch (tags[target_node]) {
                .identifier, .field_access => resolveVarIdFromExpr(self, target_node, current_cfg),
                .grouped_expression => resolveAssignedVarId(self, @intFromEnum(datas[target_node].node_and_token[0]), current_cfg),
                .array_access => resolveAssignedVarId(self, @intFromEnum(datas[target_node].node_and_node[0]), current_cfg),
                .deref => resolveAssignedVarId(self, @intFromEnum(datas[target_node].node), current_cfg),
                else => null,
            };
        }

        /// The optional whose payload an assignment to `target_node` changes: `x` for `x.? = v`. Null
        /// for any other target, also for the pointee of a payload, and for `list[i].?`: the other
        /// elements have the same id and do not change.
        pub fn resolveAssignedPayloadHolder(self: *_Engine, target_node: u32, current_cfg: *const Cfg) ?ids.VarId {
            const src = self.source orelse return null;
            const tree = src.ast() catch return null;
            const datas = tree.nodes.items(.data);
            if (target_node >= tree.nodes.len) return null;
            return switch (tree.nodes.items(.tag)[target_node]) {
                .grouped_expression => resolveAssignedPayloadHolder(self, @intFromEnum(datas[target_node].node_and_token[0]), current_cfg),
                .unwrap_optional => {
                    const optional = @intFromEnum(datas[target_node].node_and_token[0]);
                    const variable = resolveConditionVar(self, optional, current_cfg) catch return null;
                    return if (variable == null or variable.?.sharing != .none) null else variable.?.var_id;
                },
                else => null,
            };
        }

        /// Hash a field name to a u32 using FNV-1a.
        pub fn hashFieldName(name: []const u8) u32 {
            const fnv_offset: u32 = 2166136261;
            const fnv_prime: u32 = 16777619;

            var hash: u32 = fnv_offset;
            for (name) |byte| {
                hash ^= byte;
                hash *%= fnv_prime;
            }
            return hash;
        }

        /// Combine a base VarId with a field name hash to create a unique VarId for field access.
        /// Uses FNV-1a hash to combine the two values into a single u32.
        pub fn combineFieldAccessId(base_var_id: ids.VarId, field_name_hash: u32) ids.VarId {
            // Use FNV-1a hash to combine base_var_id and field_name_hash
            const fnv_offset: u32 = 2166136261;
            const fnv_prime: u32 = 16777619;

            var hash: u32 = fnv_offset;
            // Mix in the base var id
            const base_val = @intFromEnum(base_var_id);
            hash ^= @truncate(base_val & 0xFF);
            hash *%= fnv_prime;
            hash ^= @truncate((base_val >> 8) & 0xFF);
            hash *%= fnv_prime;
            hash ^= @truncate((base_val >> 16) & 0xFF);
            hash *%= fnv_prime;
            hash ^= @truncate((base_val >> 24) & 0xFF);
            hash *%= fnv_prime;
            // Mix in the field name hash
            hash ^= @truncate(field_name_hash & 0xFF);
            hash *%= fnv_prime;
            hash ^= @truncate((field_name_hash >> 8) & 0xFF);
            hash *%= fnv_prime;
            hash ^= @truncate((field_name_hash >> 16) & 0xFF);
            hash *%= fnv_prime;
            hash ^= @truncate((field_name_hash >> 24) & 0xFF);
            hash *%= fnv_prime;

            return ids.partVarId(hash);
        }

        pub fn resolveVarDeclInitNode(self: *_Engine, var_decl_node: u32) ?u32 {
            const src = self.source orelse return null;
            const tree = src.ast() catch return null;
            const full = tree.fullVarDecl(@enumFromInt(var_decl_node)) orelse return null;
            if (full.ast.init_node.unwrap()) |init_node| {
                return @intFromEnum(init_node);
            }
            return null;
        }
    };
}
