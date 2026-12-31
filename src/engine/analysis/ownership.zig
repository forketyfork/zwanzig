const std = @import("std");
const ids = @import("../../ids.zig");
const ast_walk = @import("../../ast_walk.zig");
const Cfg = @import("../../cfg.zig").Cfg;
const ProgramState = @import("../state.zig").ProgramState;
const EngineError = @import("../base.zig").EngineError;
const argument_use = @import("../../semantic/argument_use.zig");
const carried_values = @import("../../semantic/carried_values.zig");
const std_handles = @import("../../semantic/std_handles.zig");
const Expr = @import("../../semantic/types.zig").Expr;
const var_resolution_mod = @import("var_resolution.zig");

pub fn mixin(comptime _Engine: type) type {
    return struct {
        pub fn resolveCallToken(self: *_Engine, call_node: u32) ?u32 {
            const src = self.source orelse return null;
            const tree = src.ast() catch return null;
            const main_tokens = tree.nodes.items(.main_token);
            if (call_node >= main_tokens.len) return null;
            return main_tokens[call_node];
        }

        pub fn checkUseAfterFreeInCall(self: *_Engine, state: *ProgramState, call_node: u32, current_cfg: *const Cfg) EngineError!void {
            const src = self.source orelse return;
            const tree = src.ast() catch return;
            const tags = tree.nodes.items(.tag);

            if (call_node >= tags.len) return;

            var call_buf: [1]std.zig.Ast.Node.Index = undefined;
            const full_call = switch (tags[call_node]) {
                .call, .call_comma, .call_one, .call_one_comma => tree.fullCall(&call_buf, @enumFromInt(call_node)),
                else => null,
            } orelse return;

            try checkUseAfterFreeInExpr(self, state, @intFromEnum(full_call.ast.fn_expr), current_cfg);

            for (full_call.ast.params) |param| {
                try checkUseAfterFreeInExpr(self, state, @intFromEnum(param), current_cfg);
            }
        }

        pub fn checkUseAfterFreeInExpr(self: *_Engine, state: *ProgramState, expr_node: u32, current_cfg: *const Cfg) EngineError!void {
            const src = self.source orelse return;
            const tree = src.ast() catch return;
            const tags = tree.nodes.items(.tag);
            const datas = tree.nodes.items(.data);
            const main_tokens = tree.nodes.items(.main_token);

            if (expr_node >= tags.len) return;

            switch (tags[expr_node]) {
                .identifier => {
                    if (_Engine.var_resolution.resolveVarIdFromIdentifier(self, expr_node, current_cfg)) |var_id| {
                        const token = main_tokens[expr_node];
                        try state.trackUse(var_id, token);
                    }
                },
                .grouped_expression, .unwrap_optional => {
                    const data = datas[expr_node].node_and_token;
                    try checkUseAfterFreeInExpr(self, state, @intFromEnum(data[0]), current_cfg);
                },
                .slice, .slice_open, .slice_sentinel => {
                    const slice = tree.fullSlice(@enumFromInt(expr_node)) orelse return;
                    try checkUseAfterFreeInExpr(self, state, @intFromEnum(slice.ast.sliced), current_cfg);
                },
                .array_access => {
                    try checkUseOfPart(self, state, expr_node, current_cfg);
                    const pair = datas[expr_node].node_and_node;
                    try checkUseAfterFreeInExpr(self, state, @intFromEnum(pair[0]), current_cfg);
                },
                .field_access => {
                    try checkUseOfPart(self, state, expr_node, current_cfg);
                    const data = datas[expr_node].node_and_token;
                    try checkUseAfterFreeInExpr(self, state, @intFromEnum(data[0]), current_cfg);
                },
                .address_of => {
                    // The address of a variable that held freed memory is taken to give it a new
                    // value; the memory that the variable itself is in must still be valid.
                    const target = @intFromEnum(datas[expr_node].node);
                    const target_var = _Engine.var_resolution.resolveResourceVar(self, target, current_cfg);
                    const is_freed = if (target_var) |var_id| state.getRegionState(var_id) == .freed else false;
                    if (!is_freed) return checkUseAfterFreeInExpr(self, state, target, current_cfg);
                    if (var_resolution_mod.innerExpr(tree, target)) |holder| {
                        try checkUseAfterFreeInExpr(self, state, holder, current_cfg);
                    }
                },
                .deref, .@"try" => {
                    if (tags[expr_node] == .deref) try checkUseOfPart(self, state, expr_node, current_cfg);
                    const child = datas[expr_node].node;
                    try checkUseAfterFreeInExpr(self, state, @intFromEnum(child), current_cfg);
                },
                .@"catch" => {
                    const pair = datas[expr_node].node_and_node;
                    try checkUseAfterFreeInExpr(self, state, @intFromEnum(pair[0]), current_cfg);
                    try checkUseAfterFreeInExpr(self, state, @intFromEnum(pair[1]), current_cfg);
                },
                .call, .call_comma, .call_one, .call_one_comma => {
                    try checkUseAfterFreeInCall(self, state, expr_node, current_cfg);
                },
                else => {},
            }
        }

        /// Checks an element, a pointee or a field that was released on its own.
        fn checkUseOfPart(self: *_Engine, state: *ProgramState, expr_node: u32, current_cfg: *const Cfg) EngineError!void {
            const var_id = _Engine.var_resolution.resolveResourceVar(self, expr_node, current_cfg) orelse return;
            if (state.getRegionState(var_id) == .closed) {
                // The number of a closed descriptor may still be a key: `map.remove(self.fd)`.
                const value = (try _Engine.resource_calls.exprOf(self, expr_node)) orelse return;
                if (std_handles.isDescriptor(value)) return;
            }
            try state.trackUse(var_id, resolveCallToken(self, expr_node));
        }

        /// The value of the expression goes to a place that outlives the function or that the
        /// engine does not follow: every resource that it may carry is no longer tracked.
        pub fn markEscapedInExpr(self: *_Engine, state: *ProgramState, expr_node: u32, current_cfg: *const Cfg) EngineError!void {
            const expr = (try _Engine.resource_calls.exprOf(self, expr_node)) orelse return;
            var carried: std.ArrayList(carried_values.Carried) = .empty;
            defer carried.deinit(self.allocator);
            try carried_values.collect(self.allocator, expr, &carried);
            for (carried.items) |item| try escapeValue(self, state, item, .always, current_cfg);
        }

        /// `p.name` and `p.*` read what is in the memory of `p`, so they carry the resources that
        /// were stored there, but not the memory itself. `&p.name`, `p.items[0..n]` and `p.ptr` can
        /// point into it. A part of a handle, such as `file.handle`, is the handle.
        fn escapeValue(
            self: *_Engine,
            state: *ProgramState,
            carried: carried_values.Carried,
            when: enum {
                always,
                /// A pending `defer free(buf)` shows that the function still owns `buf`.
                unless_pending,
            },
            current_cfg: *const Cfg,
        ) EngineError!void {
            const src = self.source orelse return;
            const tree = src.ast() catch return;
            if (argument_use.isPlainRead(carried.value)) return;
            var is_part = false;
            var node = carried.value.node;
            var addressed = carried.addressed;
            while (true) {
                if (_Engine.var_resolution.resolveResourceVar(self, node, current_cfg)) |var_id| {
                    if (when == .unless_pending and state.store.hasPendingRelease(var_id)) return;
                    const region_state = state.getRegionState(var_id);
                    const stays = (is_part and !addressed and region_state == .allocated) or
                        (carried.receiver_of_std and region_state == .open);
                    switch (when) {
                        .always => try state.trackEscapeOwned(var_id),
                        .unless_pending => try state.trackEscapeOwnedWithoutDefer(var_id),
                    }
                    if (!stays) state.trackEscape(var_id);
                }
                if (tree.nodeTag(@enumFromInt(node)) == .field_access) {
                    const name_token = tree.nodeData(@enumFromInt(node)).node_and_token[1];
                    if (std.mem.eql(u8, tree.tokenSlice(name_token), "ptr")) addressed = true;
                }
                is_part = is_part or switch (tree.nodeTag(@enumFromInt(node))) {
                    .field_access, .array_access, .deref => true,
                    else => false,
                };
                node = var_resolution_mod.innerExpr(tree, node) orelse return;
            }
        }

        /// Reports a value that a pending `defer` frees and that the call puts into a container that
        /// lives longer. This must run before the value counts as moved, which drops the `defer`.
        fn checkInsertion(self: *_Engine, state: *ProgramState, call_node: u32, current_cfg: *const Cfg) EngineError!void {
            const src = self.source orelse return;
            const tree = src.ast() catch return;
            const tags = tree.nodes.items(.tag);
            const datas = tree.nodes.items(.data);
            const main_tokens = tree.nodes.items(.main_token);
            const token_tags = tree.tokens.items(.tag);

            if (call_node >= tags.len) return;

            var call_buf: [1]std.zig.Ast.Node.Index = undefined;
            const full_call = switch (tags[call_node]) {
                .call, .call_comma, .call_one, .call_one_comma => tree.fullCall(&call_buf, @enumFromInt(call_node)),
                else => null,
            } orelse return;

            const callee_node: u32 = @intFromEnum(full_call.ast.fn_expr);
            if (callee_node >= tags.len) return;

            const fn_name = blk: {
                switch (tags[callee_node]) {
                    .field_access => {
                        const field_access_data = datas[callee_node].node_and_token;
                        const field_token = field_access_data[1];
                        if (field_token >= token_tags.len or token_tags[field_token] != .identifier) break :blk null;
                        break :blk tree.tokenSlice(field_token);
                    },
                    .identifier => {
                        const fn_token = main_tokens[callee_node];
                        if (fn_token >= token_tags.len or token_tags[fn_token] != .identifier) break :blk null;
                        break :blk tree.tokenSlice(fn_token);
                    },
                    else => break :blk null,
                }
            } orelse return;

            if (std.mem.eql(u8, fn_name, "append") or
                std.mem.eql(u8, fn_name, "appendAssumeCapacity") or
                std.mem.eql(u8, fn_name, "appendSlice") or
                std.mem.eql(u8, fn_name, "appendSliceAssumeCapacity") or
                std.mem.eql(u8, fn_name, "insert") or
                std.mem.eql(u8, fn_name, "insertSlice") or
                std.mem.eql(u8, fn_name, "insertAssumeCapacity"))
            {
                if (full_call.ast.params.len == 0) return;
                const item_node = @intFromEnum(full_call.ast.params[full_call.ast.params.len - 1]);
                // Receiver is the base of the `<receiver>.append(...)` field access.
                // Must run before markEscapedInExpr because the latter clears the
                // deferred-free tracking we rely on here.
                if (tags[callee_node] == .field_access) {
                    const receiver_node = @intFromEnum(datas[callee_node].node_and_token[0]);
                    // *Slice methods (appendSlice / appendSliceAssumeCapacity /
                    // insertSlice) iterate the argument and copy each element. A
                    // direct slice arg (`appendSlice(out, tmp)` or `tmp[start..end]`)
                    // is consumed in the call; freeing `tmp` afterwards is safe.
                    // Nested references (`appendSlice(out, &.{tmp})` etc.) retain
                    // a reference, so they still go through the escape check.
                    const is_slice_store = std.mem.eql(u8, fn_name, "appendSlice") or
                        std.mem.eql(u8, fn_name, "appendSliceAssumeCapacity") or
                        std.mem.eql(u8, fn_name, "insertSlice");
                    const skip_escape_check = is_slice_store and isDirectSliceCopyArgument(tree, tags, datas, item_node);
                    if (!skip_escape_check) {
                        try checkDeferFreesEscapeeIntoContainer(self, state, call_node, receiver_node, item_node, current_cfg);
                    }
                }
            }
        }

        fn isDirectSliceCopyArgument(
            tree: *const std.zig.Ast,
            tags: []const std.zig.Ast.Node.Tag,
            datas: []const std.zig.Ast.Node.Data,
            expr_node: u32,
        ) bool {
            if (expr_node >= tags.len) return false;

            switch (tags[expr_node]) {
                .identifier => return true,
                .grouped_expression, .unwrap_optional => {
                    const data = datas[expr_node].node_and_token;
                    return isDirectSliceCopyArgument(tree, tags, datas, @intFromEnum(data[0]));
                },
                .slice, .slice_open, .slice_sentinel => {
                    const slice = tree.fullSlice(@enumFromInt(expr_node)) orelse return false;
                    return isDirectSliceCopyArgument(tree, tags, datas, @intFromEnum(slice.ast.sliced));
                },
                else => return false,
            }
        }

        /// Detect the "defer frees an escapee" pattern: a resource with a queued
        /// deferred-free is appended into a container whose declaration outlives
        /// the defer's enclosing block. When the block exits the defer fires and
        /// the container is left holding a dangling slice — a future use-after-free.
        ///
        /// `receiver_node` is the LHS of the `<receiver>.append(...)` field
        /// access; `item_expr_node` is the value being appended.
        pub fn checkDeferFreesEscapeeIntoContainer(
            self: *_Engine,
            state: *ProgramState,
            call_node: u32,
            receiver_node: u32,
            item_expr_node: u32,
            current_cfg: *const Cfg,
        ) EngineError!void {
            const src = self.source orelse return;
            const tree = src.ast() catch return;
            const parent_map = try self.getParentMap(tree);
            const tags = tree.nodes.items(.tag);

            const call_token = _Engine.ownership.resolveCallToken(self, call_node);

            var seen: std.AutoHashMap(ids.VarId, void) = .init(self.allocator);
            defer seen.deinit();

            try collectEscapeeViolations(
                self,
                state,
                tree,
                tags,
                parent_map,
                receiver_node,
                item_expr_node,
                call_token,
                current_cfg,
                &seen,
            );
        }

        fn collectEscapeeViolations(
            self: *_Engine,
            state: *ProgramState,
            tree: *const std.zig.Ast,
            tags: []const std.zig.Ast.Node.Tag,
            parent_map: []const u32,
            receiver_node: u32,
            expr_node: u32,
            call_token: ?u32,
            current_cfg: *const Cfg,
            seen: *std.AutoHashMap(ids.VarId, void),
        ) EngineError!void {
            const datas = tree.nodes.items(.data);
            if (expr_node >= tags.len) return;

            switch (tags[expr_node]) {
                .identifier => {
                    const var_id = _Engine.var_resolution.resolveVarIdFromIdentifier(self, expr_node, current_cfg) orelse return;
                    if (seen.contains(var_id)) return;
                    try seen.put(var_id, {});
                    const defer_scope = state.store.pendingFreeScope(var_id) orelse return;
                    // Behind the block, the `defer` has run.
                    if (!ast_walk.isAncestor(defer_scope, expr_node, parent_map)) return;
                    // Same-block locals are safe (defers fire in reverse declaration
                    // order, so the container is destroyed before the resource).
                    // Parameters, top-level decls, and any container declared outside
                    // the defer's scope are not. The bare-slice carve-out for the
                    // appendSlice / insertSlice family already excludes the byte-slice
                    // copy idiom upstream, so the remaining append/insert call shapes
                    // store by reference and a dangling escape is a real UAF.
                    if (containerOutlivesDeferScope(self, tree, tags, parent_map, receiver_node, defer_scope, current_cfg)) {
                        try state.store.recordDeferFreesEscapee(var_id, call_token);
                        state.invalidateCache();
                    }
                },
                .grouped_expression, .unwrap_optional => {
                    const data = datas[expr_node].node_and_token;
                    try collectEscapeeViolations(self, state, tree, tags, parent_map, receiver_node, @intFromEnum(data[0]), call_token, current_cfg, seen);
                },
                .slice, .slice_open, .slice_sentinel => {
                    const slice = tree.fullSlice(@enumFromInt(expr_node)) orelse return;
                    try collectEscapeeViolations(self, state, tree, tags, parent_map, receiver_node, @intFromEnum(slice.ast.sliced), call_token, current_cfg, seen);
                },
                .array_access => {
                    const pair = datas[expr_node].node_and_node;
                    try collectEscapeeViolations(self, state, tree, tags, parent_map, receiver_node, @intFromEnum(pair[0]), call_token, current_cfg, seen);
                },
                .field_access => {
                    const data = datas[expr_node].node_and_token;
                    try collectEscapeeViolations(self, state, tree, tags, parent_map, receiver_node, @intFromEnum(data[0]), call_token, current_cfg, seen);
                },
                .address_of, .deref, .@"try" => {
                    const child = datas[expr_node].node;
                    try collectEscapeeViolations(self, state, tree, tags, parent_map, receiver_node, @intFromEnum(child), call_token, current_cfg, seen);
                },
                .@"catch" => {
                    const pair = datas[expr_node].node_and_node;
                    try collectEscapeeViolations(self, state, tree, tags, parent_map, receiver_node, @intFromEnum(pair[0]), call_token, current_cfg, seen);
                    try collectEscapeeViolations(self, state, tree, tags, parent_map, receiver_node, @intFromEnum(pair[1]), call_token, current_cfg, seen);
                },
                .struct_init, .struct_init_comma, .struct_init_one, .struct_init_one_comma, .struct_init_dot, .struct_init_dot_comma, .struct_init_dot_two, .struct_init_dot_two_comma => {
                    var buf: [2]std.zig.Ast.Node.Index = undefined;
                    const struct_init = tree.fullStructInit(&buf, @enumFromInt(expr_node)) orelse return;
                    for (struct_init.ast.fields) |field| {
                        try collectEscapeeViolations(self, state, tree, tags, parent_map, receiver_node, @intFromEnum(field), call_token, current_cfg, seen);
                    }
                },
                .container_field, .container_field_init, .container_field_align => {
                    const field = tree.fullContainerField(@enumFromInt(expr_node)) orelse return;
                    if (field.ast.value_expr.unwrap()) |value_expr| {
                        try collectEscapeeViolations(self, state, tree, tags, parent_map, receiver_node, @intFromEnum(value_expr), call_token, current_cfg, seen);
                    } else if (field.ast.tuple_like) {
                        if (field.ast.type_expr.unwrap()) |value_expr| {
                            try collectEscapeeViolations(self, state, tree, tags, parent_map, receiver_node, @intFromEnum(value_expr), call_token, current_cfg, seen);
                        }
                    }
                },
                .array_init, .array_init_comma, .array_init_one, .array_init_one_comma, .array_init_dot, .array_init_dot_comma, .array_init_dot_two, .array_init_dot_two_comma => {
                    var buf: [2]std.zig.Ast.Node.Index = undefined;
                    const array_init = tree.fullArrayInit(&buf, @enumFromInt(expr_node)) orelse return;
                    for (array_init.ast.elements) |elem| {
                        try collectEscapeeViolations(self, state, tree, tags, parent_map, receiver_node, @intFromEnum(elem), call_token, current_cfg, seen);
                    }
                },
                else => {},
            }
        }

        /// The container outlives the defer scope when its declaration is not
        /// inside the block whose exit will fire the defer. Parameters and
        /// top-level decls outlive by construction. If we can't pin the
        /// receiver to an identifier (e.g. `getList().append(...)`), stay
        /// conservative and don't fire.
        fn containerOutlivesDeferScope(
            self: *_Engine,
            tree: *const std.zig.Ast,
            tags: []const std.zig.Ast.Node.Tag,
            parent_map: []const u32,
            receiver_node: u32,
            defer_scope: u32,
            current_cfg: *const Cfg,
        ) bool {
            const root_ident_node = findRootIdentifierNode(tags, tree.nodes.items(.data), receiver_node) orelse return false;
            const decl_info = _Engine.var_resolution.resolveDeclInfoFromIdentifier(self, root_ident_node, current_cfg) orelse return true;
            if (decl_info.is_top_level) return true;
            return !ast_walk.isAncestor(defer_scope, decl_info.decl_node, parent_map);
        }

        fn findRootIdentifierNode(
            tags: []const std.zig.Ast.Node.Tag,
            datas: []const std.zig.Ast.Node.Data,
            expr_node: u32,
        ) ?u32 {
            var current = expr_node;
            var depth: u32 = 0;
            while (depth < 64) : (depth += 1) {
                if (current >= tags.len) return null;
                switch (tags[current]) {
                    .identifier => return current,
                    .field_access => current = @intFromEnum(datas[current].node_and_token[0]),
                    .grouped_expression, .unwrap_optional => current = @intFromEnum(datas[current].node_and_token[0]),
                    .address_of, .deref, .@"try" => current = @intFromEnum(datas[current].node),
                    else => return null,
                }
            }
            return null;
        }

        /// Applies what the call does with the resources that it gets. A function that only reads or
        /// fills an argument leaves the resource with the caller. After any other call the owner is
        /// not known, and neither is it for the resources that a passed container holds.
        pub fn passToCall(self: *_Engine, state: *ProgramState, call_node: u32, current_cfg: *const Cfg) EngineError!void {
            const src = self.source orelse return;
            const tree = src.ast() catch return;
            if (try _Engine.resource_calls.resolveResourceCall(self, call_node)) |resource_call| switch (resource_call.kind) {
                // `allocator.dupe(u8, name)` and `dir.openFile(io, path, .{})` keep no argument, but
                // `allocator.realloc(buf, n)` takes `buf`.
                .alloc, .open => if (!argument_use.isReallocation(tree, call_node)) return,
                // `socket.close()` is a release only when `socket` is known to be a handle.
                .free, .free_owned, .close => {
                    if (try _Engine.resource_calls.resolveRelease(self, state, call_node, current_cfg) != null) return;
                },
            };
            try checkInsertion(self, state, call_node, current_cfg);
            if (!state.store.hasLiveResource()) return;

            var buffer: [1]std.zig.Ast.Node.Index = undefined;
            const full_call = tree.fullCall(&buffer, @enumFromInt(call_node)) orelse return;
            const call = (try _Engine.resource_calls.exprOf(self, call_node)) orelse return;
            if (tree.nodeTag(full_call.ast.fn_expr) == .field_access) {
                const receiver = @intFromEnum(tree.nodeData(full_call.ast.fn_expr).node_and_token[0]);
                try passArgument(self, state, call, .receiver, receiver, current_cfg);
            }
            for (full_call.ast.params, 0..) |param, i| {
                try passArgument(self, state, call, .{ .argument = @intCast(i) }, @intFromEnum(param), current_cfg);
            }
        }

        fn passArgument(
            self: *_Engine,
            state: *ProgramState,
            call: Expr,
            passed: argument_use.Passed,
            argument_node: u32,
            current_cfg: *const Cfg,
        ) EngineError!void {
            var carried: std.ArrayList(carried_values.Carried) = .empty;
            defer carried.deinit(self.allocator);
            try carried_values.collect(self.allocator, call.at(argument_node), &carried);
            // The question about the function is the expensive part, and few arguments are tracked.
            const has_resource = for (carried.items) |item| {
                if (holdsResource(self, state, item.value.node, current_cfg)) break true;
            } else false;
            if (!has_resource or !argument_use.mayKeep(call, passed)) return;
            for (carried.items) |item| {
                if (argument_use.isSystemCall(call) and isOpenHandle(self, state, item.value.node, current_cfg)) continue;
                try escapeValue(self, state, item, .unless_pending, current_cfg);
            }
        }

        /// No function of the system takes over a descriptor, except the ones that close it.
        fn isOpenHandle(self: *_Engine, state: *const ProgramState, value_node: u32, current_cfg: *const Cfg) bool {
            const var_id = _Engine.var_resolution.resolveResourceVar(self, value_node, current_cfg) orelse return false;
            return state.getRegionState(var_id) == .open;
        }

        /// `a, b = value;`: the targets hold what a call gives, and each target gets a part of a
        /// literal.
        pub fn destructure(self: *_Engine, state: *ProgramState, full: std.zig.Ast.full.AssignDestructure, current_cfg: *const Cfg) EngineError!void {
            const src = self.source orelse return;
            const tree = src.ast() catch return;
            const value: u32 = @intFromEnum(full.ast.value_expr);
            var buffer: [1]std.zig.Ast.Node.Index = undefined;
            if (tree.fullCall(&buffer, full.ast.value_expr) == null) return releaseToUnknown(self, state, value, current_cfg);
            const first: u32 = @intFromEnum(full.ast.variables[0]);
            const holder = if (tree.fullVarDecl(full.ast.variables[0]) != null)
                _Engine.var_resolution.resolveVarIdFromVarDecl(self, first)
            else
                _Engine.var_resolution.resolveResourceVar(self, first, current_cfg);
            try recordOwnershipFromExpr(self, state, value, holder orelse return, current_cfg);
        }

        /// The owner of what the expression carries is not known any more, unless a pending `defer`
        /// releases it.
        pub fn releaseToUnknown(self: *_Engine, state: *ProgramState, expr_node: u32, current_cfg: *const Cfg) EngineError!void {
            const expr = (try _Engine.resource_calls.exprOf(self, expr_node)) orelse return;
            var carried: std.ArrayList(carried_values.Carried) = .empty;
            defer carried.deinit(self.allocator);
            try carried_values.collect(self.allocator, expr, &carried);
            for (carried.items) |item| try escapeValue(self, state, item, .unless_pending, current_cfg);
        }

        /// Captures take parts of the value: the resources that a variable owns, and those that a call
        /// gives back, as in `if (wrap(buf)) |holder|`.
        pub fn releaseParts(self: *_Engine, state: *ProgramState, value_node: u32, current_cfg: *const Cfg) EngineError!void {
            if (_Engine.var_resolution.resolveResourceVar(self, value_node, current_cfg)) |var_id| {
                return state.trackEscapeOwnedWithoutDefer(var_id);
            }
            const expr = (try _Engine.resource_calls.exprOf(self, value_node)) orelse return;
            var carried: std.ArrayList(carried_values.Carried) = .empty;
            defer carried.deinit(self.allocator);
            try carried_values.collect(self.allocator, expr, &carried);
            for (carried.items) |item| {
                if (item.wrapped) try escapeValue(self, state, item, .unless_pending, current_cfg);
            }
        }

        /// `free(holder.items)` releases a resource that `holder` got as a part of a literal. The store
        /// knows that `holder` owns it, but not in which field.
        pub fn releaseHeld(self: *_Engine, state: *ProgramState, target_node: u32, current_cfg: *const Cfg) EngineError!void {
            const src = self.source orelse return;
            const tree = src.ast() catch return;
            var current = target_node;
            while (var_resolution_mod.innerExpr(tree, current)) |inner| : (current = inner) {
                const holder = _Engine.var_resolution.resolveResourceVar(self, inner, current_cfg) orelse continue;
                try state.trackEscapeOwnedWithoutDefer(holder);
            }
        }

        /// True when the expression, or a value that it is read from, is a live resource or holds
        /// one.
        fn holdsResource(self: *_Engine, state: *const ProgramState, expr_node: u32, current_cfg: *const Cfg) bool {
            const src = self.source orelse return false;
            const tree = src.ast() catch return false;
            var current: ?u32 = expr_node;
            while (current) |node| : (current = var_resolution_mod.innerExpr(tree, node)) {
                const var_id = _Engine.var_resolution.resolveResourceVar(self, node, current_cfg) orelse continue;
                if (state.store.isOwner(var_id)) return true;
                switch (state.getRegionState(var_id) orelse continue) {
                    .allocated, .open => return true,
                    .unknown, .freed, .closed, .non_allocated, .released_on_some_path => {},
                }
            }
            return false;
        }

        /// The variable `container_var` got the value of the expression. It holds the resources that
        /// are parts of the value, as in `.{ .items = buf }` and `wrap(buf)`. When the value is one
        /// of several resources, it is not known which of them the variable names, and a pointer
        /// that is computed from a resource is not followed.
        pub fn recordOwnershipFromExpr(
            self: *_Engine,
            state: *ProgramState,
            expr_node: u32,
            container_var: ids.VarId,
            current_cfg: *const Cfg,
        ) EngineError!void {
            // `dir.openFile(io, path)` opens a handle that holds neither `dir` nor `path`.
            if (try _Engine.resource_calls.resolveResourceCall(self, expr_node)) |call_info| if (call_info.kind == .open) return;
            const expr = (try _Engine.resource_calls.exprOf(self, expr_node)) orelse return;
            var carried: std.ArrayList(carried_values.Carried) = .empty;
            defer carried.deinit(self.allocator);
            try carried_values.collect(self.allocator, expr, &carried);
            for (carried.items) |item| {
                if (item.wrapped) {
                    const var_id = heldVar(self, item.value.node, current_cfg) orelse continue;
                    // `const stat = try file.stat(io);` holds no handle.
                    if (item.receiver_of_std and state.getRegionState(var_id) == .open) continue;
                    try state.trackOwnership(var_id, container_var, if (item.through_call) .may_hold else .holds);
                } else if (item.conditional or item.computed) {
                    try escapeValue(self, state, item, .unless_pending, current_cfg);
                }
            }
        }

        /// The resource that the value is, also as `bytes.ptr` when the type of `bytes` is not known.
        fn heldVar(self: *_Engine, value_node: u32, current_cfg: *const Cfg) ?ids.VarId {
            if (_Engine.var_resolution.resolveResourceVar(self, value_node, current_cfg)) |var_id| return var_id;
            const src = self.source orelse return null;
            const tree = src.ast() catch return null;
            const node: std.zig.Ast.Node.Index = @enumFromInt(value_node);
            if (tree.nodeTag(node) != .field_access) return null;
            const holder, const name_token = tree.nodeData(node).node_and_token;
            if (!std.mem.eql(u8, tree.tokenSlice(name_token), "ptr")) return null;
            return _Engine.var_resolution.resolveResourceVar(self, @intFromEnum(holder), current_cfg);
        }

        fn baseEscapes(
            self: *_Engine,
            state: *ProgramState,
            tree: *const std.zig.Ast,
            base_node: u32,
            container_var: ids.VarId,
        ) bool {
            const tags = tree.nodes.items(.tag);
            const main_tokens = tree.nodes.items(.main_token);
            const token_tags = tree.tokens.items(.tag);

            if (base_node < tags.len and tags[base_node] == .identifier) {
                const token = main_tokens[base_node];
                if (token < token_tags.len and token_tags[token] == .identifier) {
                    const name = tree.tokenSlice(token);
                    if (std.mem.eql(u8, name, "self")) {
                        return true;
                    }
                }
            }

            if (self.type_context) |type_ctx| {
                if (ids.varToken(container_var)) |token| {
                    const var_name = tree.tokenSlice(token);
                    if (type_ctx.getDeclType(var_name)) |type_info| {
                        if (type_info.kind == .pointer) {
                            return true;
                        }
                    }
                }
            }

            return state.getRegionState(container_var) == null;
        }

        pub fn escapeOwnedFromFieldBase(
            self: *_Engine,
            state: *ProgramState,
            tree: *const std.zig.Ast,
            base_node: u32,
            container_var: ids.VarId,
            resource_var: ids.VarId,
        ) EngineError!void {
            if (baseEscapes(self, state, tree, base_node, container_var)) {
                try state.trackEscapeOwned(resource_var);
                state.trackEscape(resource_var);
            }
        }

        pub fn recordOwnershipFromFieldAssign(
            self: *_Engine,
            state: *ProgramState,
            lhs_node: u32,
            rhs_node: u32,
            current_cfg: *const Cfg,
        ) EngineError!void {
            const src = self.source orelse return;
            const tree = src.ast() catch return;
            const tags = tree.nodes.items(.tag);
            const datas = tree.nodes.items(.data);

            if (lhs_node >= tags.len or tags[lhs_node] != .field_access) return;

            const field_access_data = datas[lhs_node].node_and_token;
            const base_node = @intFromEnum(field_access_data[0]);
            const container_var = _Engine.var_resolution.resolveResourceVar(self, base_node, current_cfg) orelse return;
            const resource_var = _Engine.var_resolution.resolveResourceVar(self, rhs_node, current_cfg) orelse return;
            try state.trackOwnership(resource_var, container_var, .holds);
            try _Engine.ownership.escapeOwnedFromFieldBase(self, state, tree, base_node, container_var, resource_var);
        }
    };
}
