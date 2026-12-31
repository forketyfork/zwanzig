const std = @import("std");
const compat = @import("../../compat.zig");
const ast_walk = @import("../../ast_walk.zig");
const call_utils = @import("../../analysis/call_utils.zig");
const allocator_utils = @import("../../analysis/allocator_utils.zig");
const Config = @import("../../config.zig").Config;
const Cfg = @import("../../cfg.zig").Cfg;
const ids = @import("../../ids.zig");
const acquisitions = @import("../../semantic/acquisitions.zig");
const carried_values = @import("../../semantic/carried_values.zig");
const std_handles = @import("../../semantic/std_handles.zig");
const Expr = @import("../../semantic/types.zig").Expr;
const var_resolution_mod = @import("var_resolution.zig");
const ProgramState = @import("../state.zig").ProgramState;
const EngineError = @import("../base.zig").EngineError;

const ResourceCallKind = enum {
    alloc,
    free,
    free_owned,
    open,
    close,
};

/// What a call does to a resource. This follows from the source alone, not from the state.
pub const ResourceCall = struct {
    kind: ResourceCallKind,
    target_expr: ?u32,
    call_node: u32,
    /// `target_expr` is the value before the dot of a method named `close`. The name alone
    /// does not say that the value is a handle, nor that it is the value that is closed.
    is_close_method: bool = false,
};

pub fn mixin(comptime _Engine: type) type {
    return struct {
        pub const Release = struct {
            action: enum { free, free_owned, close },
            /// The expression that names the released resource.
            target: u32,
            var_id: ids.VarId,
            call_token: ?u32,
        };

        /// True for a call that releases a resource, also when it releases one that is not known.
        pub fn isReleaseCall(self: *_Engine, expr_node: u32) EngineError!bool {
            const call_info = (try resolveResourceCall(self, expr_node)) orelse return false;
            return switch (call_info.kind) {
                .free, .free_owned, .close => true,
                .alloc, .open => false,
            };
        }

        /// The resource that the call `call_node` releases, or null when the call is not a release
        /// or the released value is not known.
        pub fn resolveRelease(self: *_Engine, state: *const ProgramState, call_node: u32, current_cfg: *const Cfg) EngineError!?Release {
            const src = self.source orelse return null;
            const tree = src.ast() catch return null;
            const call_info = (try resolveResourceCallFromCall(self, tree, call_node)) orelse return null;
            var target = call_info.target_expr orelse return null;
            // `close(@intCast(fd))` closes `fd`, when `fd` is known to be a resource. Any other number
            // is no name of what it leads to.
            while (try exprOf(self, target)) |expr| {
                const operand = carried_values.castOperand(expr) orelse break;
                if (carried_values.pointerCastOperand(expr) == null and !isKnownResource(self, state, operand.node, current_cfg)) break;
                target = operand.node;
            }
            const var_id = switch (call_info.kind) {
                .alloc, .open => return null,
                .free, .free_owned => _Engine.var_resolution.resolveResourceVar(self, target, current_cfg),
                .close => try closedVar(self, state, tree, call_info, target, current_cfg),
            } orelse return null;
            return .{
                .action = switch (call_info.kind) {
                    .alloc, .open => unreachable,
                    .free => .free,
                    .free_owned => .free_owned,
                    .close => .close,
                },
                .target = target,
                .var_id = var_id,
                .call_token = _Engine.ownership.resolveCallToken(self, call_info.call_node),
            };
        }

        fn closedVar(
            self: *_Engine,
            state: *const ProgramState,
            tree: *const std.zig.Ast,
            call_info: ResourceCall,
            target: u32,
            current_cfg: *const Cfg,
        ) EngineError!?ids.VarId {
            if (!call_info.is_close_method) {
                return trackedHandle(self, state, tree, target, current_cfg) orelse
                    (try declaredHandle(self, tree, target, current_cfg)) orelse
                    _Engine.var_resolution.resolveResourceVar(self, target, current_cfg);
            }

            if (_Engine.var_resolution.resolveResourceVar(self, target, current_cfg)) |var_id| {
                if (isOpenOrClosed(state, var_id)) return var_id;
            }
            // `loop.close(file)`: the handle is an argument.
            var index: usize = 0;
            while (call_utils.callParam(tree, call_info.call_node, index)) |arg| : (index += 1) {
                if (trackedHandle(self, state, tree, arg, current_cfg)) |var_id| return var_id;
            }
            return try declaredHandle(self, tree, target, current_cfg);
        }

        fn isKnownResource(self: *_Engine, state: *const ProgramState, expr_node: u32, current_cfg: *const Cfg) bool {
            const var_id = _Engine.var_resolution.resolveResourceVar(self, expr_node, current_cfg) orelse return false;
            if (state.store.isOwner(var_id)) return true;
            return switch (state.getRegionState(var_id) orelse return false) {
                .allocated, .open, .freed, .closed, .released_on_some_path => true,
                .unknown, .non_allocated => false,
            };
        }

        fn isOpenOrClosed(state: *const ProgramState, var_id: ids.VarId) bool {
            return switch (state.getRegionState(var_id) orelse return false) {
                .open, .closed, .released_on_some_path => true,
                .unknown, .allocated, .freed, .non_allocated => false,
            };
        }

        /// The handle in the store that the expression is, or is the descriptor of: `file` for
        /// `file.handle`.
        fn trackedHandle(self: *_Engine, state: *const ProgramState, tree: *const std.zig.Ast, expr_node: u32, current_cfg: *const Cfg) ?ids.VarId {
            var current: ?u32 = expr_node;
            while (current) |node| : (current = descriptorOwner(tree, node)) {
                const var_id = _Engine.var_resolution.resolveResourceVar(self, node, current_cfg) orelse continue;
                if (isOpenOrClosed(state, var_id)) return var_id;
            }
            return null;
        }

        /// Like `trackedHandle`, for a value that the store does not know but whose declared type
        /// is a handle.
        fn declaredHandle(self: *_Engine, tree: *const std.zig.Ast, expr_node: u32, current_cfg: *const Cfg) EngineError!?ids.VarId {
            var found: ?ids.VarId = null;
            var current: ?u32 = expr_node;
            while (current) |node| : (current = descriptorOwner(tree, node)) {
                const value = (try exprOf(self, node)) orelse return found;
                if (!std_handles.isHandle(value)) continue;
                found = _Engine.var_resolution.resolveResourceVar(self, node, current_cfg);
            }
            return found;
        }

        fn descriptorOwner(tree: *const std.zig.Ast, expr_node: u32) ?u32 {
            if (tree.nodeTag(@enumFromInt(expr_node)) != .field_access) return null;
            const owner, const name_token = tree.nodeData(@enumFromInt(expr_node)).node_and_token;
            for (std_handles.descriptor_fields) |name| {
                if (std.mem.eql(u8, tree.tokenSlice(name_token), name)) return @intFromEnum(owner);
            }
            return null;
        }

        pub fn exprOf(self: *_Engine, node: u32) EngineError!?Expr {
            const src = self.source orelse return null;
            return (try src.semantics()).expr(node);
        }

        /// Collects the calls that release a resource whenever the expression is evaluated, such as
        /// both of `errno(close(a)) == errno(close(b))`. The branches of an `if`, a `switch` or a
        /// `catch` are left out, because they are not always evaluated.
        fn collectReleases(self: *_Engine, tree: *const std.zig.Ast, expr_node: u32, found: *std.ArrayList(u32)) EngineError!void {
            const node: std.zig.Ast.Node.Index = @enumFromInt(expr_node);
            switch (tree.nodeTag(node)) {
                .call, .call_comma, .call_one, .call_one_comma => {
                    if (try isReleaseCall(self, expr_node)) return found.append(self.allocator, expr_node);
                },
                .@"catch", .@"orelse", .bool_and, .bool_or => {
                    return collectReleases(self, tree, @intFromEnum(tree.nodeData(node).node_and_node[0]), found);
                },
                .block, .block_semicolon, .block_two, .block_two_semicolon => return,
                .@"if", .if_simple, .@"switch", .switch_comma => return,
                .@"while", .while_simple, .while_cont, .@"for", .for_simple => return,
                .@"defer", .@"errdefer", .fn_decl, .test_decl => return,
                .container_decl, .container_decl_trailing, .container_decl_two, .container_decl_two_trailing => return,
                .container_decl_arg, .container_decl_arg_trailing => return,
                .tagged_union, .tagged_union_trailing, .tagged_union_two, .tagged_union_two_trailing => return,
                .tagged_union_enum_tag, .tagged_union_enum_tag_trailing => return,
                else => {},
            }
            var children: ReleaseChildren = .{ .engine = self, .found = found };
            try ast_walk.walkChildren(ReleaseChildren, tree, expr_node, &children, ReleaseChildren.visit);
        }

        const ReleaseChildren = struct {
            engine: *_Engine,
            found: *std.ArrayList(u32),

            fn visit(tree: *const std.zig.Ast, child: u32, self: *ReleaseChildren) EngineError!void {
                try collectReleases(self.engine, tree, child, self.found);
            }
        };

        /// The calls that `collectReleases` finds. The caller owns the memory.
        pub fn releasesIn(self: *_Engine, expr_node: u32) EngineError![]const u32 {
            const src = self.source orelse return &.{};
            const tree = src.ast() catch return &.{};
            var found: std.ArrayList(u32) = .empty;
            errdefer found.deinit(self.allocator);
            try collectReleases(self, tree, expr_node, &found);
            return found.toOwnedSlice(self.allocator);
        }

        /// Applies the releases that the evaluation of the expression makes, or checks the
        /// resources that it reads when it makes none.
        pub fn releaseOrUse(self: *_Engine, state: *ProgramState, expr_node: u32, current_cfg: *const Cfg) EngineError!void {
            const calls = try releasesIn(self, expr_node);
            defer self.allocator.free(calls);
            if (calls.len == 0) {
                try _Engine.ownership.checkUseAfterFreeInExpr(self, state, expr_node, current_cfg);
                return _Engine.regions.applyCalls(self, state, expr_node, current_cfg);
            }
            for (calls) |call_node| {
                if (try resolveRelease(self, state, call_node, current_cfg)) |release| {
                    try checkHolder(self, state, release, current_cfg);
                    try _Engine.ownership.releaseHeld(self, state, release.target, current_cfg);
                    switch (release.action) {
                        .free => try state.trackFree(release.var_id, release.call_token),
                        .free_owned => try state.trackFreeOwned(release.var_id, release.call_token),
                        .close => try state.trackClose(release.var_id, release.call_token),
                    }
                } else {
                    try forgetUnresolved(self, state, call_node, current_cfg);
                    try _Engine.ownership.checkUseAfterFreeInCall(self, state, call_node, current_cfg);
                    try _Engine.regions.applyCalls(self, state, call_node, current_cfg);
                }
            }
        }

        /// The call releases something that has no name in the source, such as `x.ptr` where the
        /// type of `x` is not known. What it may stand for is not known to be allocated any more.
        pub fn forgetUnresolved(self: *_Engine, state: *ProgramState, call_node: u32, current_cfg: *const Cfg) EngineError!void {
            const src = self.source orelse return;
            const tree = src.ast() catch return;
            const call_info = (try resolveResourceCallFromCall(self, tree, call_node)) orelse return;
            const target = call_info.target_expr orelse return;
            try _Engine.regions.forgetPointedInto(self, state, target, current_cfg);
        }

        /// True when no path leads through the function without a release of the parameter.
        pub fn alwaysReleases(self: *_Engine, state: *const ProgramState, fn_node: ids.AstNodeId, param_var: ids.VarId) EngineError!bool {
            return alwaysReleasesWithin(self, state, fn_node, param_var, 8);
        }

        fn alwaysReleasesWithin(self: *_Engine, state: *const ProgramState, fn_node: ids.AstNodeId, param_var: ids.VarId, call_depth: u32) EngineError!bool {
            if (self.released_params.get(param_var)) |known| return known;
            // The answer for a function that calls itself.
            try self.released_params.put(param_var, false);
            const result = !try hasWayWithoutRelease(self, state, fn_node, param_var, call_depth);
            try self.released_params.put(param_var, result);
            return result;
        }

        fn hasWayWithoutRelease(self: *_Engine, state: *const ProgramState, fn_node: ids.AstNodeId, param_var: ids.VarId, call_depth: u32) EngineError!bool {
            const cfg = self.getOrBuildFunctionCfg(fn_node) orelse return true;
            const visited = try self.allocator.alloc(bool, cfg.nodeCount());
            defer self.allocator.free(visited);
            @memset(visited, false);
            var pending: std.ArrayList(ids.CfgNodeId) = .empty;
            defer pending.deinit(self.allocator);
            try pending.append(self.allocator, cfg.entry);
            while (pending.pop()) |node| {
                if (node == cfg.exit) return true;
                if (visited[ids.cfgIndex(node)]) continue;
                visited[ids.cfgIndex(node)] = true;
                if (try nodeReleases(self, state, cfg, node, param_var, call_depth)) continue;
                for (cfg.edges.items) |edge| {
                    if (edge.from == node) try pending.append(self.allocator, edge.to);
                }
            }
            return false;
        }

        fn nodeReleases(self: *_Engine, state: *const ProgramState, cfg: *const Cfg, node: ids.CfgNodeId, param_var: ids.VarId, call_depth: u32) EngineError!bool {
            const ir_node = cfg.nodes.items[ids.cfgIndex(node)].ir_node;
            const ast_node = ir_node.ast_node orelse return false;
            // The body of a deferred statement has nodes of its own.
            if (ir_node.tag == .defer_stmt or ir_node.tag == .errdefer_stmt) return false;
            const calls = try releasesIn(self, ast_node);
            defer self.allocator.free(calls);
            for (calls) |call_node| {
                const release = (try resolveRelease(self, state, call_node, cfg)) orelse continue;
                if (release.var_id == param_var and release.action != .free_owned) return true;
            }
            if (ir_node.tag != .call or call_depth == 0) return false;

            const called_fn = self.resolveFunctionCall(ast_node) orelse return false;
            const tree = (self.source orelse return false).ast() catch return false;
            const call = (try exprOf(self, ast_node)) orelse return false;
            const callee = call.callee() orelse return false;
            var buffer: [1]std.zig.Ast.Node.Index = undefined;
            const proto = tree.fullFnProto(&buffer, @enumFromInt(ids.astIndex(called_fn))) orelse return false;
            var params = proto.iterate(tree);
            var index: u32 = 0;
            while (params.next()) |param| : (index += 1) {
                const argument = callee.argument(call, index) orelse continue;
                if (_Engine.var_resolution.resolveResourceVar(self, argument.node, cfg) != param_var) continue;
                const passed_var = ids.varId(param.name_token orelse continue);
                if (try alwaysReleasesWithin(self, state, called_fn, passed_var, call_depth - 1)) return true;
            }
            return false;
        }

        /// `free(list[0])` reads the memory of `list`.
        fn checkHolder(self: *_Engine, state: *ProgramState, release: Release, current_cfg: *const Cfg) EngineError!void {
            const src = self.source orelse return;
            const tree = src.ast() catch return;
            var current = release.target;
            while (var_resolution_mod.innerExpr(tree, current)) |inner| : (current = inner) {
                const holder = _Engine.var_resolution.resolveResourceVar(self, inner, current_cfg) orelse continue;
                if (holder == release.var_id) continue;
                return _Engine.ownership.checkUseAfterFreeInExpr(self, state, inner, current_cfg);
            }
        }

        /// Applies the releases and the calls in the condition of an `if`, a `while` or a `switch`.
        pub fn releaseInCondition(self: *_Engine, state: *ProgramState, branch_node: u32, current_cfg: *const Cfg) EngineError!void {
            const src = self.source orelse return;
            const tree = src.ast() catch return;
            const node: std.zig.Ast.Node.Index = @enumFromInt(branch_node);
            var condition: std.zig.Ast.Node.Index = undefined;
            var has_capture = true;
            switch (tree.nodeTag(node)) {
                .@"if", .if_simple => {
                    const full = tree.fullIf(node) orelse return;
                    condition = full.ast.cond_expr;
                    has_capture = full.payload_token != null;
                },
                .@"while", .while_simple, .while_cont => {
                    const full = tree.fullWhile(node) orelse return;
                    condition = full.ast.cond_expr;
                    has_capture = full.payload_token != null;
                },
                .@"switch", .switch_comma => condition = tree.switchFull(node).ast.condition,
                else => return,
            }
            try _Engine.regions.applyCalls(self, state, @intFromEnum(condition), current_cfg);
            // The arms capture parts of the value, and the engine does not follow which.
            if (has_capture) try _Engine.ownership.releaseParts(self, state, @intFromEnum(condition), current_cfg);
            const calls = try releasesIn(self, @intFromEnum(condition));
            defer self.allocator.free(calls);
            for (calls) |call_node| try releaseOrUse(self, state, call_node, current_cfg);
        }

        /// A close that fails does not say whether the handle is still open.
        pub fn forgetFailedCloses(self: *_Engine, state: *ProgramState, expr_node: u32, current_cfg: *const Cfg) EngineError!void {
            const calls = try releasesIn(self, expr_node);
            defer self.allocator.free(calls);
            for (calls) |call_node| {
                const release = (try resolveRelease(self, state, call_node, current_cfg)) orelse continue;
                if (release.action == .close) try state.trackUnknown(release.var_id);
            }
        }

        /// Like `releaseOrUse`, for the value of a declaration, an assignment or a `return`. The
        /// graph evaluates a `try`, a `catch` or a `switch` there in a node of its own, which
        /// applies the releases.
        pub fn releaseOrUseValue(self: *_Engine, state: *ProgramState, value_node: u32, current_cfg: *const Cfg) EngineError!void {
            const src = self.source orelse return;
            const tree = src.ast() catch return;
            switch (tree.nodeTag(@enumFromInt(value_node))) {
                .@"try", .@"catch" => {
                    const calls = try releasesIn(self, value_node);
                    defer self.allocator.free(calls);
                    if (calls.len != 0) return;
                },
                else => {},
            }
            try releaseOrUse(self, state, value_node, current_cfg);
        }

        pub fn resolveResourceCall(self: *_Engine, expr_node: u32) EngineError!?ResourceCall {
            const src = self.source orelse return null;
            const tree = src.ast() catch return null;
            return try resolveResourceCallFromExpr(self, tree, expr_node);
        }

        pub fn isDefinitelyNonAlloc(self: *_Engine, expr_node: u32) EngineError!bool {
            const src = self.source orelse return false;
            const tree = src.ast() catch return false;
            return try isDefinitelyNonAllocExpr(self, tree, expr_node);
        }

        pub fn resolveResourceCallFromExpr(self: *_Engine, tree: *const std.zig.Ast, expr_node: u32) EngineError!?ResourceCall {
            const tags = tree.nodes.items(.tag);
            const datas = tree.nodes.items(.data);

            if (expr_node >= tags.len) return null;
            const tag = tags[expr_node];

            return switch (tag) {
                .call, .call_comma, .call_one, .call_one_comma => try resolveResourceCallFromCall(self, tree, expr_node),
                .@"try" => try resolveResourceCallFromExpr(self, tree, @intFromEnum(datas[expr_node].node)),
                .@"catch" => blk: {
                    const pair = datas[expr_node].node_and_node;
                    if (try resolveResourceCallFromExpr(self, tree, @intFromEnum(pair[0]))) |call_info| {
                        break :blk call_info;
                    }
                    break :blk try resolveResourceCallFromExpr(self, tree, @intFromEnum(pair[1]));
                },
                .unwrap_optional, .grouped_expression => try resolveResourceCallFromExpr(self, tree, @intFromEnum(datas[expr_node].node_and_token[0])),
                .slice, .slice_open, .slice_sentinel => blk: {
                    const slice = tree.fullSlice(@enumFromInt(expr_node)) orelse break :blk null;
                    break :blk try resolveResourceCallFromExpr(self, tree, @intFromEnum(slice.ast.sliced));
                },
                else => null,
            };
        }

        pub fn resolveResourceCallFromCall(self: *_Engine, tree: *const std.zig.Ast, call_ast_node: u32) EngineError!?ResourceCall {
            if (self.resource_calls_by_node.get(call_ast_node)) |known| return known;
            const call_info = try classifyCall(self, tree, call_ast_node);
            try self.resource_calls_by_node.put(call_ast_node, call_info);
            return call_info;
        }

        fn classifyCall(self: *_Engine, tree: *const std.zig.Ast, call_ast_node: u32) EngineError!?ResourceCall {
            const tags = tree.nodes.items(.tag);

            if (call_ast_node >= tags.len) return null;
            const call_info = call_utils.resolveCall(tree, call_ast_node, &self.fqn_buffer) orelse return null;

            const first_arg: ?u32 = if (call_info.param_count > 0)
                call_utils.callParam(tree, call_ast_node, 0)
            else
                null;

            // Priority 1: Config-driven resource models
            if (self.config) |config| {
                // Get return type info if available
                var return_type_str: ?[]const u8 = null;
                if (self.type_context) |type_ctx| {
                    if (type_ctx.getExpressionType(call_ast_node)) |ti| {
                        return_type_str = ti.type_str;
                    }
                }

                // Match against config resource models
                if (config.matchResourceModel(call_info.method_name, if (Config.comparesReceiver(config.resource_models, call_info.method_name)) try receiverTypeName(self, call_info.base_node) else null, return_type_str, call_info.fqn)) |model_kind| {
                    const kind: ResourceCallKind = switch (model_kind) {
                        .alloc => .alloc,
                        .free => .free,
                        .free_owned => .free_owned,
                        .open => .open,
                        .close => .close,
                    };
                    const target_expr: ?u32 = switch (kind) {
                        .free, .close => if (first_arg) |arg| arg else call_info.base_node,
                        .free_owned => if (call_info.base_node) |base| base else first_arg,
                        else => null,
                    };
                    return .{ .kind = kind, .target_expr = target_expr, .call_node = call_ast_node };
                }
            }

            // Priority 2: Built-in heuristics (allocator methods)
            if (call_info.base_node) |base_node| {
                if (allocator_utils.isAllocatorExpr(tree, self.type_context, base_node)) {
                    if (std.mem.eql(u8, call_info.method_name, "alloc") or
                        std.mem.eql(u8, call_info.method_name, "dupe") or
                        std.mem.eql(u8, call_info.method_name, "create"))
                    {
                        if (try isReleasedAtOnce(self, base_node)) return null;
                        return .{ .kind = .alloc, .target_expr = null, .call_node = call_ast_node };
                    }
                    if (std.mem.eql(u8, call_info.method_name, "free") or std.mem.eql(u8, call_info.method_name, "destroy")) {
                        return .{ .kind = .free, .target_expr = first_arg, .call_node = call_ast_node };
                    }
                }
            }

            if (std.mem.eql(u8, call_info.method_name, "allocPrint")) {
                if (first_arg) |arg_node| {
                    if (allocator_utils.isAllocatorExpr(tree, self.type_context, arg_node)) {
                        if (try isReleasedAtOnce(self, arg_node)) return null;
                        return .{ .kind = .alloc, .target_expr = null, .call_node = call_ast_node };
                    }
                }
            }

            // Priority 3: Type-based open detection with strict type info.
            const type_status = classifyResourceReturningCall(self, call_ast_node);
            if (type_status == .resource) {
                return .{ .kind = .open, .target_expr = null, .call_node = call_ast_node };
            }

            // Priority 4: Name-based open detection with known base types (only when type info is missing).
            if (type_status == .unknown) {
                if (call_info.base_node) |base_node| {
                    if ((std.mem.eql(u8, call_info.method_name, "open") or
                        std.mem.eql(u8, call_info.method_name, "openFile") or
                        std.mem.eql(u8, call_info.method_name, "openDir") or
                        std.mem.eql(u8, call_info.method_name, "openIterableDir") or
                        std.mem.eql(u8, call_info.method_name, "createFile")) and
                        isKnownOpenBase(self, tree, base_node))
                    {
                        return .{ .kind = .open, .target_expr = null, .call_node = call_ast_node };
                    }
                }
            }

            if (try exprOf(self, call_ast_node)) |call| {
                if (std_handles.closesFirstArgument(call)) {
                    return .{ .kind = .close, .target_expr = first_arg, .call_node = call_ast_node };
                }
            }
            if (std.mem.eql(u8, call_info.method_name, "close")) {
                if (call_info.base_node) |base_node| {
                    return .{ .kind = .close, .target_expr = base_node, .call_node = call_ast_node, .is_close_method = true };
                }
            }
            return null;
        }

        fn isReleasedAtOnce(self: *_Engine, allocator_node: u32) EngineError!bool {
            return acquisitions.isReleasedAtOnce((try exprOf(self, allocator_node)) orelse return false);
        }

        fn receiverTypeName(self: *_Engine, base_node: ?u32) EngineError!?[]const u8 {
            return ((try exprOf(self, base_node orelse return null)) orelse return null).receiverTypeName();
        }

        const ResourceReturnStatus = enum {
            unknown,
            resource,
            non_resource,
        };

        /// Classify whether a call returns a known resource type.
        /// Uses strict type information and avoids name-only heuristics.
        pub fn classifyResourceReturningCall(self: *_Engine, call_ast_node: u32) ResourceReturnStatus {
            const type_ctx = self.type_context orelse return .unknown;
            if (type_ctx.getExpressionTypeStrict(call_ast_node)) |strict_info| {
                if (strict_info.type_str) |type_str| {
                    if (std.mem.eql(u8, type_str, "std.fs.File") or
                        std.mem.eql(u8, type_str, "std.posix.fd_t") or
                        std.mem.eql(u8, type_str, "std.fs.Dir") or
                        std.mem.eql(u8, type_str, "std.fs.IterableDir"))
                    {
                        return .resource;
                    }
                    return .non_resource;
                }

                return switch (strict_info.kind) {
                    .int,
                    .uint,
                    .float,
                    .bool_type,
                    .void_type,
                    .error_union,
                    => .non_resource,
                    else => .unknown,
                };
            }

            if (type_ctx.getExpressionType(call_ast_node)) |loose_info| {
                if (loose_info.type_str) |type_str| {
                    if (std.mem.eql(u8, type_str, "std.fs.File") or
                        std.mem.eql(u8, type_str, "std.posix.fd_t") or
                        std.mem.eql(u8, type_str, "std.fs.Dir") or
                        std.mem.eql(u8, type_str, "std.fs.IterableDir"))
                    {
                        return .resource;
                    }
                }
            }

            return .unknown;
        }

        pub fn isKnownOpenBase(self: *_Engine, tree: *const std.zig.Ast, base_node: u32) bool {
            _ = self;
            const tags = tree.nodes.items(.tag);
            const datas = tree.nodes.items(.data);
            const token_tags = tree.tokens.items(.tag);
            const main_tokens = tree.nodes.items(.main_token);

            if (base_node >= tags.len) return false;
            switch (tags[base_node]) {
                .identifier => {
                    const base_token = main_tokens[base_node];
                    if (base_token >= token_tags.len or token_tags[base_token] != .identifier) return false;
                    const base_name = tree.tokenSlice(base_token);
                    return std.mem.eql(u8, base_name, "posix");
                },
                .field_access => {
                    const field_access_data = datas[base_node].node_and_token;
                    const base_expr = @intFromEnum(field_access_data[0]);
                    const field_token = field_access_data[1];
                    if (field_token >= token_tags.len or token_tags[field_token] != .identifier) return false;
                    const field_name = tree.tokenSlice(field_token);
                    if (!std.mem.eql(u8, field_name, "posix") and !std.mem.eql(u8, field_name, "fs")) return false;
                    if (base_expr >= tags.len or tags[base_expr] != .identifier) return false;
                    const base_token = main_tokens[base_expr];
                    if (base_token >= token_tags.len or token_tags[base_token] != .identifier) return false;
                    const base_name = tree.tokenSlice(base_token);
                    return std.mem.eql(u8, base_name, "std");
                },
                else => return false,
            }
        }

        pub fn isDefinitelyNonAllocExpr(self: *_Engine, tree: *const std.zig.Ast, expr_node: u32) EngineError!bool {
            if (try resolveResourceCallFromExpr(self, tree, expr_node)) |call_info| {
                return call_info.kind != .alloc and call_info.kind != .open;
            }

            const tags = tree.nodes.items(.tag);
            const datas = tree.nodes.items(.data);

            if (expr_node >= tags.len) return false;
            return switch (tags[expr_node]) {
                // `free` of a slice of length 0 does nothing, so `&.{}` is not in this list. A pointer
                // that comes from elsewhere can lead to an allocation.
                .slice, .slice_open, .slice_sentinel => blk: {
                    const slice = tree.fullSlice(@enumFromInt(expr_node)) orelse break :blk false;
                    break :blk try isDefinitelyNonAllocExpr(self, tree, @intFromEnum(slice.ast.sliced));
                },
                .address_of => try isDefinitelyNonAllocExpr(self, tree, @intFromEnum(datas[expr_node].node)),
                .array_cat => true,
                .array_init,
                .array_init_comma,
                .array_init_one,
                .array_init_one_comma,
                .array_init_dot,
                .array_init_dot_comma,
                .array_init_dot_two,
                .array_init_dot_two_comma,
                => blk: {
                    var buffer: [2]std.zig.Ast.Node.Index = undefined;
                    const array_init = tree.fullArrayInit(&buffer, @enumFromInt(expr_node)) orelse break :blk false;
                    break :blk array_init.ast.elements.len != 0;
                },
                .struct_init,
                .struct_init_comma,
                .struct_init_one,
                .struct_init_one_comma,
                .struct_init_dot,
                .struct_init_dot_comma,
                .struct_init_dot_two,
                .struct_init_dot_two_comma,
                => !isEmptyArray(tree, expr_node) and
                    (try isOtherStruct(self, tree, expr_node) or holdsOnlyLiterals(tree, expr_node)),
                .grouped_expression, .unwrap_optional => blk: {
                    const data = datas[expr_node].node_and_token;
                    break :blk try isDefinitelyNonAllocExpr(self, tree, @intFromEnum(data[0]));
                },
                .@"try" => try isDefinitelyNonAllocExpr(self, tree, @intFromEnum(datas[expr_node].node)),
                .@"catch" => blk: {
                    const pair = datas[expr_node].node_and_node;
                    const left = try isDefinitelyNonAllocExpr(self, tree, @intFromEnum(pair[0]));
                    const right = try isDefinitelyNonAllocExpr(self, tree, @intFromEnum(pair[1]));
                    break :blk left and right;
                },
                else => compat.isArrayMultTag(tags[expr_node]),
            };
        }

        /// True for `[_]u8{}`, which has the syntax of a struct literal.
        fn isEmptyArray(tree: *const std.zig.Ast, expr_node: u32) bool {
            var buffer: [2]std.zig.Ast.Node.Index = undefined;
            const struct_init = tree.fullStructInit(&buffer, @enumFromInt(expr_node)) orelse return false;
            const type_node = struct_init.ast.type_expr.unwrap() orelse return struct_init.ast.fields.len == 0;
            return tree.fullArrayType(type_node) != null;
        }

        /// True for a struct literal whose type is spelled and is not a handle.
        fn isOtherStruct(self: *_Engine, tree: *const std.zig.Ast, expr_node: u32) EngineError!bool {
            var buffer: [2]std.zig.Ast.Node.Index = undefined;
            const struct_init = tree.fullStructInit(&buffer, @enumFromInt(expr_node)) orelse return false;
            const type_node = struct_init.ast.type_expr.unwrap() orelse blk: {
                const parent_map = try self.getParentMap(tree);
                const parent: std.zig.Ast.Node.Index = @enumFromInt(parent_map[expr_node]);
                const decl = tree.fullVarDecl(parent) orelse return false;
                break :blk decl.ast.type_node.unwrap() orelse return false;
            };
            return !std_handles.isHandleType((try exprOf(self, @intFromEnum(type_node))) orelse return false);
        }

        /// True for a struct literal that takes no value from elsewhere: `File{ .handle = 0 }`, but
        /// not `File{ .handle = fd }`, which holds what `fd` holds.
        fn holdsOnlyLiterals(tree: *const std.zig.Ast, expr_node: u32) bool {
            var buffer: [2]std.zig.Ast.Node.Index = undefined;
            const struct_init = tree.fullStructInit(&buffer, @enumFromInt(expr_node)) orelse
                return switch (tree.nodeTag(@enumFromInt(expr_node))) {
                    .number_literal, .string_literal, .multiline_string_literal, .char_literal, .enum_literal, .negation => true,
                    // `true`, `false`, `null` and `undefined`.
                    .identifier => std.zig.primitives.isPrimitive(tree.tokenSlice(tree.nodeMainToken(@enumFromInt(expr_node)))),
                    else => false,
                };
            for (struct_init.ast.fields) |field| {
                if (!holdsOnlyLiterals(tree, @intFromEnum(field))) return false;
            }
            return true;
        }
    };
}
