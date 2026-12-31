const std = @import("std");
const compat = @import("../../compat.zig");
const call_utils = @import("../../analysis/call_utils.zig");
const allocator_utils = @import("../../analysis/allocator_utils.zig");
const Config = @import("../../config.zig").Config;
const Cfg = @import("../../cfg.zig").Cfg;
const ids = @import("../../ids.zig");
const std_handles = @import("../../semantic/std_handles.zig");
const Expr = @import("../../semantic/types.zig").Expr;
const ProgramState = @import("../state.zig").ProgramState;
const EngineError = @import("../base.zig").EngineError;

pub fn mixin(comptime _Engine: type) type {
    return struct {
        const ResourceCallKind = enum {
            alloc,
            free,
            free_owned,
            open,
            close,
        };

        const ResourceCall = struct {
            kind: ResourceCallKind,
            target_expr: ?u32,
            call_node: u32,
            /// `target_expr` is the value before the dot of a method named `close`. The name alone
            /// does not say that the value is a handle, nor that it is the value that is closed.
            is_close_method: bool = false,
        };

        pub const Release = struct {
            action: enum { free, free_owned, close },
            var_id: ids.VarId,
            call_token: ?u32,
        };

        /// True for a call that releases a resource, also when it releases one that is not known.
        fn isReleaseCall(self: *_Engine, expr_node: u32) bool {
            const call_info = resolveResourceCall(self, expr_node) orelse return false;
            return switch (call_info.kind) {
                .free, .free_owned, .close => true,
                .alloc, .open => false,
            };
        }

        /// The resource that the call `call_node` releases, or null when the call is not a release
        /// or the released value is not known.
        pub fn resolveRelease(self: *_Engine, state: *const ProgramState, call_node: u32, current_cfg: *const Cfg) ?Release {
            const src = self.source orelse return null;
            const tree = src.ast() catch return null;
            const call_info = resolveResourceCallFromCall(self, tree, call_node) orelse return null;
            const target = call_info.target_expr orelse return null;
            const var_id = switch (call_info.kind) {
                .alloc, .open => return null,
                .free, .free_owned => _Engine.var_resolution.resolveVarIdFromExpr(self, target, current_cfg),
                .close => closedVar(self, state, tree, call_info, target, current_cfg),
            } orelse return null;
            return .{
                .action = switch (call_info.kind) {
                    .alloc, .open => unreachable,
                    .free => .free,
                    .free_owned => .free_owned,
                    .close => .close,
                },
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
        ) ?ids.VarId {
            const target_var = _Engine.var_resolution.resolveVarIdFromExpr(self, target, current_cfg);
            if (!call_info.is_close_method) return openHolder(self, state, tree, target, current_cfg) orelse target_var;

            if (target_var) |var_id| {
                if (state.getRegionState(var_id)) |target_state| switch (target_state) {
                    .open, .closed => return var_id,
                    .unknown, .allocated, .freed, .non_allocated => {},
                };
            }
            // `loop.close(file)`: the handle is an argument.
            var index: usize = 0;
            while (call_utils.callParam(tree, call_info.call_node, index)) |arg| : (index += 1) {
                if (openHolder(self, state, tree, arg, current_cfg)) |var_id| return var_id;
            }
            const value = exprOf(self, target) orelse return null;
            return if (std_handles.isHandle(value)) target_var else null;
        }

        /// The open resource that the expression is, or is a part of: `file` for `file.handle`.
        fn openHolder(self: *_Engine, state: *const ProgramState, tree: *const std.zig.Ast, expr_node: u32, current_cfg: *const Cfg) ?ids.VarId {
            var current = expr_node;
            while (true) {
                if (_Engine.var_resolution.resolveVarIdFromExpr(self, current, current_cfg)) |var_id| {
                    if (state.getRegionState(var_id) == .open) return var_id;
                }
                current = _Engine.var_resolution.holderNode(tree, current) orelse return null;
            }
        }

        fn exprOf(self: *_Engine, node: u32) ?Expr {
            const src = self.source orelse return null;
            const file = src.semantics() catch |err|
                std.debug.panic("failed to read the declared types of {s}: {s}", .{ src.getFilePath(), @errorName(err) });
            return file.expr(node);
        }

        /// The call that releases a resource when the expression is evaluated: the expression
        /// itself, or the call below `try`, before `catch` or in parentheses. The handler of a
        /// `catch` has its own node in the graph.
        fn releaseCallIn(self: *_Engine, expr_node: u32) ?u32 {
            const src = self.source orelse return null;
            const tree = src.ast() catch return null;
            const datas = tree.nodes.items(.data);
            var current = expr_node;
            while (true) {
                current = switch (tree.nodes.items(.tag)[current]) {
                    .@"try" => @intFromEnum(datas[current].node),
                    .@"catch" => @intFromEnum(datas[current].node_and_node[0]),
                    .grouped_expression => @intFromEnum(datas[current].node_and_token[0]),
                    .call, .call_comma, .call_one, .call_one_comma => return if (isReleaseCall(self, current)) current else null,
                    else => return null,
                };
            }
        }

        /// Applies the release that the evaluation of the expression makes, or checks the
        /// resources that it reads.
        pub fn releaseOrUse(self: *_Engine, state: *ProgramState, expr_node: u32, current_cfg: *const Cfg) EngineError!void {
            const call_node = releaseCallIn(self, expr_node) orelse
                return _Engine.ownership.checkUseAfterFreeInExpr(self, state, expr_node, current_cfg);
            const release = resolveRelease(self, state, call_node, current_cfg) orelse return;
            switch (release.action) {
                .free => try state.trackFree(release.var_id, release.call_token),
                .free_owned => try state.trackFreeOwned(release.var_id, release.call_token),
                .close => try state.trackClose(release.var_id, release.call_token),
            }
        }

        /// Like `releaseOrUse`, for the value of a declaration, an assignment or a `return`. The
        /// graph evaluates a `try` or a `catch` there in a node of its own, which applies the
        /// release.
        pub fn releaseOrUseValue(self: *_Engine, state: *ProgramState, value_node: u32, current_cfg: *const Cfg) EngineError!void {
            const src = self.source orelse return;
            const tree = src.ast() catch return;
            switch (tree.nodes.items(.tag)[value_node]) {
                .@"try", .@"catch" => if (releaseCallIn(self, value_node) != null) return,
                else => {},
            }
            try releaseOrUse(self, state, value_node, current_cfg);
        }

        pub fn resolveResourceCall(self: *_Engine, expr_node: u32) ?ResourceCall {
            const src = self.source orelse return null;
            const tree = src.ast() catch return null;
            return resolveResourceCallFromExpr(self, tree, expr_node);
        }

        pub fn isDefinitelyNonAlloc(self: *_Engine, expr_node: u32) bool {
            const src = self.source orelse return false;
            const tree = src.ast() catch return false;
            return isDefinitelyNonAllocExpr(self, tree, expr_node);
        }

        pub fn resolveResourceCallFromExpr(self: *_Engine, tree: *const std.zig.Ast, expr_node: u32) ?ResourceCall {
            const tags = tree.nodes.items(.tag);
            const datas = tree.nodes.items(.data);

            if (expr_node >= tags.len) return null;
            const tag = tags[expr_node];

            return switch (tag) {
                .call, .call_comma, .call_one, .call_one_comma => resolveResourceCallFromCall(self, tree, expr_node),
                .@"try" => resolveResourceCallFromExpr(self, tree, @intFromEnum(datas[expr_node].node)),
                .@"catch" => blk: {
                    const pair = datas[expr_node].node_and_node;
                    if (resolveResourceCallFromExpr(self, tree, @intFromEnum(pair[0]))) |call_info| {
                        break :blk call_info;
                    }
                    break :blk resolveResourceCallFromExpr(self, tree, @intFromEnum(pair[1]));
                },
                .unwrap_optional, .grouped_expression => resolveResourceCallFromExpr(self, tree, @intFromEnum(datas[expr_node].node_and_token[0])),
                .slice, .slice_open, .slice_sentinel => blk: {
                    const slice = tree.fullSlice(@enumFromInt(expr_node)) orelse break :blk null;
                    break :blk resolveResourceCallFromExpr(self, tree, @intFromEnum(slice.ast.sliced));
                },
                else => null,
            };
        }

        pub fn resolveResourceCallFromCall(self: *_Engine, tree: *const std.zig.Ast, call_ast_node: u32) ?ResourceCall {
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
                if (config.matchResourceModel(call_info.method_name, if (Config.comparesReceiver(config.resource_models, call_info.method_name)) receiverTypeName(self, call_info.base_node) else null, return_type_str, call_info.fqn)) |model_kind| {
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

            if (exprOf(self, call_ast_node)) |call| {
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

        fn receiverTypeName(self: *_Engine, base_node: ?u32) ?[]const u8 {
            return (exprOf(self, base_node orelse return null) orelse return null).receiverTypeName();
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

        pub fn isDefinitelyNonAllocExpr(self: *_Engine, tree: *const std.zig.Ast, expr_node: u32) bool {
            if (resolveResourceCallFromExpr(self, tree, expr_node)) |call_info| {
                return call_info.kind != .alloc and call_info.kind != .open;
            }

            const tags = tree.nodes.items(.tag);
            const datas = tree.nodes.items(.data);

            if (expr_node >= tags.len) return false;
            return switch (tags[expr_node]) {
                .slice,
                .slice_open,
                .slice_sentinel,
                .address_of,
                .array_cat,
                .array_init,
                .array_init_comma,
                .array_init_one,
                .array_init_one_comma,
                .array_init_dot,
                .array_init_dot_comma,
                .array_init_dot_two,
                .array_init_dot_two_comma,
                => true,
                .struct_init,
                .struct_init_comma,
                .struct_init_one,
                .struct_init_one_comma,
                .struct_init_dot,
                .struct_init_dot_comma,
                .struct_init_dot_two,
                .struct_init_dot_two_comma,
                => holdsOnlyLiterals(tree, expr_node),
                .grouped_expression, .unwrap_optional => blk: {
                    const data = datas[expr_node].node_and_token;
                    break :blk isDefinitelyNonAllocExpr(self, tree, @intFromEnum(data[0]));
                },
                .@"try" => isDefinitelyNonAllocExpr(self, tree, @intFromEnum(datas[expr_node].node)),
                .@"catch" => blk: {
                    const pair = datas[expr_node].node_and_node;
                    const left = isDefinitelyNonAllocExpr(self, tree, @intFromEnum(pair[0]));
                    const right = isDefinitelyNonAllocExpr(self, tree, @intFromEnum(pair[1]));
                    break :blk left and right;
                },
                else => compat.isArrayMultTag(tags[expr_node]),
            };
        }

        /// True for a struct literal that takes no value from elsewhere: `File{ .handle = 0 }`, but
        /// not `File{ .handle = fd }`, which holds what `fd` holds.
        fn holdsOnlyLiterals(tree: *const std.zig.Ast, expr_node: u32) bool {
            var buffer: [2]std.zig.Ast.Node.Index = undefined;
            const struct_init = tree.fullStructInit(&buffer, @enumFromInt(expr_node)) orelse
                return switch (tree.nodeTag(@enumFromInt(expr_node))) {
                    .number_literal, .string_literal, .multiline_string_literal, .char_literal, .enum_literal, .negation => true,
                    else => false,
                };
            for (struct_init.ast.fields) |field| {
                if (!holdsOnlyLiterals(tree, @intFromEnum(field))) return false;
            }
            return true;
        }
    };
}
