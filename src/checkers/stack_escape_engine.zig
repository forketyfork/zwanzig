const std = @import("std");
const log = std.log.scoped(.stack_escape_engine);
const checker_mod = @import("../checker.zig");
const compat = @import("../compat.zig");
const Checker = checker_mod.Checker;
const CheckerError = checker_mod.CheckerError;
const Diagnostic = checker_mod.Diagnostic;
const Source = @import("../source.zig").Source;
const TypeContext = @import("../type_context.zig").TypeContext;
const Config = @import("../config.zig").Config;
const EscapeCapture = @import("../config.zig").EscapeCapture;
const ids = @import("../ids.zig");
const types = @import("../semantic/types.zig");
const views = @import("../semantic/views.zig");
const std_models = @import("../semantic/std_models.zig");
const returned_params = @import("../semantic/returned_params.zig");
const ReturnedParam = returned_params.ReturnedParam;
const origins = @import("../semantic/origins.zig");
const Origin = origins.Origin;
const OriginState = origins.OriginState;
const FieldOrigin = origins.FieldOrigin;
const FieldChain = origins.FieldChain;
const FieldNames = origins.FieldNames;
const Path = origins.Path;
const max_path_depth = origins.max_path_depth;
const element_field = origins.element_field;
const allocated_field = origins.allocated_field;
const mergeOrigin = origins.mergeOrigin;
const comptime_known = @import("../semantic/comptime_known.zig");
const ComptimeKnown = comptime_known.ComptimeKnown;
const identifierName = types.identifierName;
const storageRoot = types.storageRoot;
const Cfg = @import("../cfg.zig").Cfg;
const EdgeKind = @import("../cfg.zig").EdgeKind;
const ast_walk = @import("../ast_walk.zig");
const call_utils = @import("../analysis/call_utils.zig");
const allocator_utils = @import("../analysis/allocator_utils.zig");
const type_exprs = @import("../analysis/type_exprs.zig");
const control_flow = @import("../analysis/control_flow.zig");

pub const default_helper_depth: u32 = 3;

pub const StackEscapeEngineChecker = struct {
    pub const checker: Checker = .{
        .name = "stack-escape-engine",
        .default_severity = .err,
        .checkAstFn = checkAst,
    };

    const CallInfo = call_utils.CallInfo;

    const EscapeMatch = struct {
        param_indices: []const u32,
        captures_into: EscapeCapture,
        is_thread_spawn: bool,
    };

    const AnalysisContext = struct {
        src: *Source,
        tree: *const std.zig.Ast,
        allocator: std.mem.Allocator,
        /// The names and declared types of the file.
        file: *const types.File,
        /// The analyzed function.
        fn_node: u32,
        known: ComptimeKnown,
        type_ctx: ?*TypeContext,
        config: ?*const Config,
        helper_depth: u32,
        fqn_buffer: *[256]u8,
        field_names: *FieldNames,
        /// Locals whose storage may be reached through a pointer; see `collectAddressTaken`.
        address_taken: *const std.AutoHashMap(ids.VarId, void),
        call_results: *CallResults,
        deferred_frees: *std.ArrayList(DeferredFree),
        container_uses: *const std.AutoHashMap(ids.VarId, ContainerUses),
        loop_joins: *std.ArrayList(LoopJoin),
    };

    /// What the called functions return of their parameters. The answer for a call does not
    /// depend on the dataflow, which asks for it on every visit of the call.
    const CallResults = struct {
        arena: std.heap.ArenaAllocator,
        by_call: std.AutoHashMapUnmanaged(Key, []const ReturnedParam) = .empty,

        const Key = struct { call_node: u32, depth: u32 };

        fn deinit(self: *CallResults) void {
            self.arena.deinit();
        }

        fn get(self: *CallResults, call_node: u32, callee: types.Callee, depth: u32) ![]const ReturnedParam {
            const allocator = self.arena.allocator();
            const key: Key = .{ .call_node = call_node, .depth = depth };
            if (self.by_call.get(key)) |known| return known;
            const returned = try returned_params.returnedParams(allocator, callee, depth);
            try self.by_call.put(allocator, key, returned);
            return returned;
        }
    };

    fn checkAst(
        src: *Source,
        allocator: std.mem.Allocator,
        diagnostics: *std.ArrayList(Diagnostic),
        context: checker_mod.CheckerContext,
    ) CheckerError!void {
        const tree = src.ast() catch return;
        const tags = tree.nodes.items(.tag);

        const file = try src.semantics();
        var address_taken = std.AutoHashMap(ids.VarId, void).init(allocator);
        defer address_taken.deinit();
        try collectAddressTaken(file, &address_taken);
        var call_results: CallResults = .{ .arena = .init(allocator) };
        defer call_results.deinit();
        var locals = try comptime_known.LocalAnswers.init(allocator, file);
        defer locals.deinit(allocator);
        var container_uses = std.AutoHashMap(ids.VarId, ContainerUses).init(allocator);
        defer container_uses.deinit();
        try collectContainerUses(allocator, file, &container_uses);

        for (0..tags.len) |i| {
            if (tags[i] == .fn_decl) {
                try analyzeFunction(src, allocator, ids.astId(@intCast(i)), diagnostics, context, file, &address_taken, &call_results, &locals, &container_uses);
            }
        }
    }

    fn analyzeFunction(
        src: *Source,
        allocator: std.mem.Allocator,
        fn_node: ids.AstNodeId,
        diagnostics: *std.ArrayList(Diagnostic),
        context: checker_mod.CheckerContext,
        file: *const types.File,
        address_taken: *const std.AutoHashMap(ids.VarId, void),
        call_results: *CallResults,
        locals: *comptime_known.LocalAnswers,
        container_uses: *const std.AutoHashMap(ids.VarId, ContainerUses),
    ) CheckerError!void {
        var cfg_handle = (context.getOrBuildCfg(allocator, src, fn_node) catch return) orelse return;
        defer cfg_handle.deinit();

        const tree = src.ast() catch return;
        var fqn_buffer: [256]u8 = undefined;
        var field_names: FieldNames = .{ .allocator = allocator };
        defer field_names.deinit();
        const helper_depth = if (context.config) |config|
            config.escape_max_depth orelse default_helper_depth
        else
            default_helper_depth;

        var deferred_frees: std.ArrayList(DeferredFree) = .empty;
        defer deferred_frees.deinit(allocator);
        var loop_joins: std.ArrayList(LoopJoin) = .empty;
        defer loop_joins.deinit(allocator);

        var analysis_ctx = AnalysisContext{
            .src = src,
            .tree = tree,
            .allocator = allocator,
            .file = file,
            .fn_node = ids.astIndex(fn_node),
            .known = .{ .file = file, .fn_node = ids.astIndex(fn_node), .locals = locals },
            .type_ctx = context.type_context,
            .config = context.config,
            .helper_depth = helper_depth,
            .fqn_buffer = &fqn_buffer,
            .field_names = &field_names,
            .address_taken = address_taken,
            .call_results = call_results,
            .deferred_frees = &deferred_frees,
            .container_uses = container_uses,
            .loop_joins = &loop_joins,
        };

        var call_cfg_map = std.AutoHashMap(u32, ids.CfgNodeId).init(allocator);
        defer call_cfg_map.deinit();
        try buildCallCfgMap(cfg_handle.cfg, &call_cfg_map);

        var spawn_sites: std.ArrayList(SpawnSite) = .empty;
        defer spawn_sites.deinit(allocator);

        var spawn_seen = std.AutoHashMap(u32, usize).init(allocator);
        defer spawn_seen.deinit();

        var join_nodes = std.AutoHashMap(ids.VarId, std.ArrayList(ids.CfgNodeId)).init(allocator);
        defer deinitVarNodeMap(allocator, &join_nodes);

        var detach_nodes = std.AutoHashMap(ids.VarId, std.ArrayList(ids.CfgNodeId)).init(allocator);
        defer deinitVarNodeMap(allocator, &detach_nodes);

        var direct_join_spawns = std.AutoHashMap(u32, void).init(allocator);
        defer direct_join_spawns.deinit();

        var direct_detach_spawns = std.AutoHashMap(u32, void).init(allocator);
        defer direct_detach_spawns.deinit();

        try collectThreadCalls(
            &analysis_ctx,
            cfg_handle.cfg,
            &call_cfg_map,
            &spawn_sites,
            &spawn_seen,
            &join_nodes,
            &detach_nodes,
            &direct_join_spawns,
            &direct_detach_spawns,
        );

        var spawn_join_guaranteed = std.AutoHashMap(u32, bool).init(allocator);
        defer spawn_join_guaranteed.deinit();
        try computeJoinGuarantees(
            &analysis_ctx,
            cfg_handle.cfg,
            spawn_sites.items,
            &join_nodes,
            &detach_nodes,
            &direct_join_spawns,
            &direct_detach_spawns,
            &spawn_join_guaranteed,
        );
        for (cfg_handle.cfg.nodes.items) |node| {
            if (node.ir_node.tag == .defer_stmt) try collectDeferredFree(&analysis_ctx, node.ir_node.ast_node orelse continue);
        }

        try runDataflow(
            allocator,
            &analysis_ctx,
            cfg_handle.cfg,
            &spawn_join_guaranteed,
            diagnostics,
        );
    }

    const SpawnSite = struct {
        call_node: u32,
        cfg_node: ids.CfgNodeId,
        thread_var: ?ids.VarId,
        has_error_edge: bool,
        /// Set when `thread_var` is an array or list and the handle is an element of it.
        element: ?Element = null,
    };

    fn buildCallCfgMap(
        cfg: *const Cfg,
        map: *std.AutoHashMap(u32, ids.CfgNodeId),
    ) !void {
        for (cfg.nodes.items) |node| {
            if (node.ir_node.tag != .call) continue;
            if (node.ir_node.ast_node) |ast_node| {
                try map.put(ast_node, node.index);
            }
        }
    }

    fn deinitVarNodeMap(allocator: std.mem.Allocator, map: *std.AutoHashMap(ids.VarId, std.ArrayList(ids.CfgNodeId))) void {
        var iter = map.valueIterator();
        while (iter.next()) |list| {
            list.deinit(allocator);
        }
        map.deinit();
    }

    fn collectThreadCalls(
        ctx: *AnalysisContext,
        cfg: *const Cfg,
        call_cfg_map: *const std.AutoHashMap(u32, ids.CfgNodeId),
        spawn_sites: *std.ArrayList(SpawnSite),
        spawn_seen: *std.AutoHashMap(u32, usize),
        join_nodes: *std.AutoHashMap(ids.VarId, std.ArrayList(ids.CfgNodeId)),
        detach_nodes: *std.AutoHashMap(ids.VarId, std.ArrayList(ids.CfgNodeId)),
        direct_join_spawns: *std.AutoHashMap(u32, void),
        direct_detach_spawns: *std.AutoHashMap(u32, void),
    ) !void {
        for (cfg.nodes.items) |node| {
            const ast_node = node.ir_node.ast_node orelse continue;
            try collectLoopJoin(ctx, node.ir_node.tag, ast_node, node.index);

            switch (node.ir_node.tag) {
                .var_decl => try handleVarDeclSpawn(ctx, ast_node, node.index, call_cfg_map, spawn_sites, spawn_seen),
                .assign => try handleAssignSpawn(ctx, node.ir_node, node.index, call_cfg_map, spawn_sites, spawn_seen),
                .call => {
                    if (isThreadSpawnCall(ctx, ast_node)) {
                        try appendSpawnSite(spawn_sites, spawn_seen, ast_node, node.index, null, false, ctx.allocator);
                    }
                    try handleThreadMethodCall(
                        ctx,
                        ast_node,
                        node.index,
                        join_nodes,
                        detach_nodes,
                        direct_join_spawns,
                        direct_detach_spawns,
                    );
                },
                .defer_stmt => try handleDeferredThreadCalls(
                    ctx,
                    ast_node,
                    node.index,
                    join_nodes,
                    detach_nodes,
                    direct_join_spawns,
                    direct_detach_spawns,
                ),
                .try_expr, .catch_expr => {
                    // A call in the handler of the `catch` has a node of its own.
                    const operand = if (node.ir_node.tag == .catch_expr)
                        @intFromEnum(ctx.tree.nodeData(@enumFromInt(ast_node)).node_and_node[0])
                    else
                        ast_node;
                    const call_node = unwrapCallNode(ctx.tree, operand) orelse continue;
                    if (isThreadSpawnCall(ctx, call_node)) {
                        try appendSpawnSite(spawn_sites, spawn_seen, call_node, node.index, null, true, ctx.allocator);
                        // The check does not follow a handle that goes into a larger value.
                        if (try isPartOfValue(ctx, ast_node)) try direct_join_spawns.put(call_node, {});
                    }
                    try handleThreadMethodCall(
                        ctx,
                        call_node,
                        node.index,
                        join_nodes,
                        detach_nodes,
                        direct_join_spawns,
                        direct_detach_spawns,
                    );
                },
                else => {},
            }
        }
    }

    fn handleVarDeclSpawn(
        ctx: *AnalysisContext,
        var_decl_node: u32,
        cfg_node: ids.CfgNodeId,
        call_cfg_map: *const std.AutoHashMap(u32, ids.CfgNodeId),
        spawn_sites: *std.ArrayList(SpawnSite),
        spawn_seen: *std.AutoHashMap(u32, usize),
    ) !void {
        const tree = ctx.tree;
        const tags = tree.nodes.items(.tag);
        const token_tags = tree.tokens.items(.tag);

        if (var_decl_node >= tags.len) return;
        const full = tree.fullVarDecl(@enumFromInt(var_decl_node)) orelse return;
        const name_token = full.ast.mut_token + 1;
        if (name_token >= token_tags.len or token_tags[name_token] != .identifier) return;
        const var_id = ids.varId(name_token);

        const init_node = full.ast.init_node.unwrap() orelse return;
        const init_idx = @intFromEnum(init_node);
        const call_node = unwrapCallNode(tree, init_idx) orelse return;

        if (!isThreadSpawnCall(ctx, call_node)) return;
        const spawn_cfg = call_cfg_map.get(call_node) orelse cfg_node;

        const has_error_edge = failsWithSpawn(tree, init_idx, call_node);
        try appendSpawnSite(spawn_sites, spawn_seen, call_node, spawn_cfg, var_id, has_error_edge, ctx.allocator);
    }

    fn handleAssignSpawn(
        ctx: *AnalysisContext,
        ir_node: @import("../ir.zig").IrNode,
        cfg_node: ids.CfgNodeId,
        call_cfg_map: *const std.AutoHashMap(u32, ids.CfgNodeId),
        spawn_sites: *std.ArrayList(SpawnSite),
        spawn_seen: *std.AutoHashMap(u32, usize),
    ) !void {
        const tree = ctx.tree;
        const tags = tree.nodes.items(.tag);
        const datas = tree.nodes.items(.data);

        const ast_node = ir_node.ast_node orelse return;
        if (ast_node >= tags.len) return;
        if (tags[ast_node] != .assign) return;

        const pair = datas[ast_node].node_and_node;
        const lhs_node = @intFromEnum(pair[0]);
        const rhs_node = @intFromEnum(pair[1]);

        const call_node = unwrapCallNode(tree, rhs_node) orelse return;
        if (!isThreadSpawnCall(ctx, call_node)) return;

        const element = elementOf(ctx, lhs_node);
        const var_id = if (element) |known| known.container else varOf(ctx, lhs_node) orelse return;
        const spawn_cfg = call_cfg_map.get(call_node) orelse cfg_node;

        const has_error_edge = failsWithSpawn(tree, rhs_node, call_node);
        try appendSpawnSite(spawn_sites, spawn_seen, call_node, spawn_cfg, var_id, has_error_edge, ctx.allocator);
        const index = spawn_seen.get(call_node) orelse unreachable;
        spawn_sites.items[index].element = element;
    }

    /// True when `expr_node` handles the error of `spawn_call` with `try` or `catch`. A `catch`
    /// whose handler has the spawn in it handles the error of something else.
    fn failsWithSpawn(tree: *const std.zig.Ast, expr_node: u32, spawn_call: u32) bool {
        const node: std.zig.Ast.Node.Index = @enumFromInt(expr_node);
        return switch (tree.nodeTag(node)) {
            .@"try" => true,
            .@"catch" => unwrapCallNode(tree, @intFromEnum(tree.nodeData(node).node_and_node[0])) == spawn_call,
            .grouped_expression => failsWithSpawn(tree, @intFromEnum(tree.nodeData(node).node_and_token[0]), spawn_call),
            else => false,
        };
    }

    /// An element of a local array or list that keeps a thread handle.
    const Element = struct {
        container: ids.VarId,
        /// The array or list, or the part of it that a loop iterates.
        container_node: u32,
        /// The index in `threads[index]`; null for an element that a `for` loop gives.
        index: ?std.zig.Ast.Node.Index = null,
        /// The loop that takes another element in each round.
        loop_node: ?u32,
    };

    /// `threads[i]`, or `t` and `t.*` in `for (&threads) |*t|`. Null when the container is not a
    /// local of its own: a field or a row of one is not told apart from the others.
    fn elementOf(ctx: *AnalysisContext, handle_node: u32) ?Element {
        const tree = ctx.tree;
        const node: std.zig.Ast.Node.Index = @enumFromInt(handle_node);
        switch (tree.nodeTag(node)) {
            .deref => return elementOf(ctx, @intFromEnum(tree.nodeData(node).node)),
            .identifier => {
                const decl = ctx.file.declOf(handle_node) orelse return null;
                const input = iteratedBy(ctx, decl) orelse return null;
                return .{ .container = localContainer(ctx, input) orelse return null, .container_node = input, .loop_node = decl.node };
            },
            .array_access => {
                const container, const index = tree.nodeData(node).node_and_node;
                const container_node: u32 = @intFromEnum(container);
                return .{ .container = localContainer(ctx, container_node) orelse return null, .container_node = container_node, .index = index, .loop_node = loopOfIndex(ctx, index) };
            },
            else => return null,
        }
    }

    fn localContainer(ctx: *AnalysisContext, container_node: u32) ?ids.VarId {
        const tree = ctx.tree;
        var node: std.zig.Ast.Node.Index = @enumFromInt(container_node);
        while (true) {
            switch (tree.nodeTag(node)) {
                .identifier => return if (ctx.file.isLocalOf(@intFromEnum(node), ctx.fn_node)) varOf(ctx, @intFromEnum(node)) else null,
                .grouped_expression => node = tree.nodeData(node).node_and_token[0],
                .slice, .slice_open, .slice_sentinel => node = (tree.fullSlice(node) orelse return null).ast.sliced,
                .field_access => {
                    if (std_models.itemsElementType(ctx.file.expr(@intFromEnum(node)), max_type_depth) == null) return null;
                    node = tree.nodeData(node).node_and_token[0];
                },
                else => return null,
            }
        }
    }

    /// What the `for` loop iterates that gives the capture `decl`.
    fn iteratedBy(ctx: *AnalysisContext, decl: anytype) ?u32 {
        const tree = ctx.tree;
        if (decl.kind != .capture) return null;
        const loop = tree.fullFor(@enumFromInt(decl.node)) orelse return null;
        var index: usize = 0;
        for (loop.payload_token..decl.name_token) |token| {
            if (tree.tokenTag(@intCast(token)) == .comma) index += 1;
        }
        if (index >= loop.ast.inputs.len) return null;
        const input = loop.ast.inputs[index];
        return @intFromEnum(if (tree.nodeTag(input) == .address_of) tree.nodeData(input).node else input);
    }

    /// The loop that counts with `index`: `for (0..n) |i|`, or a loop that adds one to the
    /// variable, or takes one from it, in each round. Of several loops around both, it is the
    /// outermost one that does not start the count again.
    fn loopOfIndex(ctx: *AnalysisContext, index: std.zig.Ast.Node.Index) ?u32 {
        const tree = ctx.tree;
        if (tree.nodeTag(index) != .identifier) return null;
        const decl = ctx.file.declOf(@intFromEnum(index)) orelse return null;
        if (iteratedBy(ctx, decl)) |input| {
            return if (tree.nodeTag(@enumFromInt(input)) == .for_range) decl.node else null;
        }
        var found: ?u32 = null;
        for (tree.nodes.items(.tag), 0..) |tag, i| {
            if (!isLoopTag(tag)) continue;
            const loop: u32 = @intCast(i);
            if (!containsNode(tree, loop, @intFromEnum(index)) or tree.firstToken(@enumFromInt(loop)) < decl.name_token) continue;
            const node: std.zig.Ast.Node.Index = @enumFromInt(loop);
            const first = tree.firstToken(node);
            const last = tree.lastToken(node);
            if (!isChanged(ctx, index, .step, first, last) or isChanged(ctx, index, .assignment, first, last)) continue;
            const outermost = found orelse loop;
            if (containsNode(tree, loop, outermost)) found = loop;
        }
        return found;
    }

    /// True when a statement between the two tokens changes the variable that `ident` names: a
    /// `.step` is `i += 1;` or `i -= 1;`, an `.assignment` gives it another value.
    fn isChanged(ctx: *AnalysisContext, ident: std.zig.Ast.Node.Index, by: enum { step, assignment }, first: u32, last: u32) bool {
        const tree = ctx.tree;
        const id = ctx.file.bindings.resolve(@intFromEnum(ident)) orelse return false;
        for (tree.nodes.items(.tag), 0..) |tag, i| {
            const is_kind = switch (by) {
                .step => tag == .assign_add or tag == .assign_sub,
                .assignment => tag == .assign,
            };
            if (!is_kind) continue;
            const node: std.zig.Ast.Node.Index = @enumFromInt(i);
            const variable, const value = tree.nodeData(node).node_and_node;
            if (tree.nodeTag(variable) != .identifier or ctx.file.bindings.resolve(@intFromEnum(variable)) != id) continue;
            const token = tree.nodeMainToken(node);
            if (token < first or token > last) continue;
            if (by == .assignment) return true;
            if (tree.nodeTag(value) == .number_literal and std.mem.eql(u8, tree.tokenSlice(tree.nodeMainToken(value)), "1")) return true;
        }
        return false;
    }

    fn isLoopTag(tag: std.zig.Ast.Node.Tag) bool {
        return switch (tag) {
            .@"for", .for_simple, .@"while", .while_simple, .while_cont => true,
            else => false,
        };
    }

    /// True when each round of the innermost loop around `inner` runs it again without a join of
    /// the threads of `handle` in between. A join in the loop, a condition around `inner`, or a
    /// jump may belong together with the round, as in `if (i > 0) t.join();` or `catch continue`:
    /// such a loop does not count, unless `handle` is a variable of the round itself.
    fn runsAgainUnjoined(ctx: *AnalysisContext, inner: u32, handle: ids.VarId) bool {
        const tree = ctx.tree;
        var innermost: ?u32 = null;
        for (tree.nodes.items(.tag), 0..) |tag, i| {
            const loop: u32 = @intCast(i);
            if (!isLoopTag(tag) or loop == inner or !containsNode(tree, loop, inner)) continue;
            const known = innermost orelse loop;
            if (containsNode(tree, known, loop)) innermost = loop;
        }
        const loop = innermost orelse return false;
        const first = tree.firstToken(@enumFromInt(loop));
        const last = tree.lastToken(@enumFromInt(loop));
        if (ids.varIndex(handle) > first) return true;
        for (first..last) |token| switch (tree.tokenTag(@intCast(token))) {
            .keyword_break, .keyword_continue => return false,
            else => {},
        };
        for (tree.nodes.items(.tag), 0..) |tag, i| {
            const node: u32 = @intCast(i);
            switch (tag) {
                .@"if", .if_simple, .@"switch", .switch_comma => {
                    if (containsNode(tree, loop, node) and containsNode(tree, node, inner)) return false;
                },
                .call, .call_comma, .call_one, .call_one_comma => {
                    if (!containsNode(tree, loop, node)) continue;
                    const method = threadMethod(tree, node) orelse continue;
                    if (method.kind != .join) continue;
                    const joined = if (elementOf(ctx, method.base_node)) |element| element.container else varOf(ctx, method.base_node);
                    if (joined == handle) return false;
                },
                else => {},
            }
        }
        return true;
    }

    /// A loop that joins each element of a local array or list, where it stands or in a `defer`.
    const LoopJoin = struct {
        container: ids.VarId,
        loop_node: u32,
        /// The loop header, or the `defer` or `errdefer` that holds the loop.
        cfg_node: ids.CfgNodeId,
        deferred: ?struct { node: u32, on_error_only: bool } = null,
    };

    /// Records the containers whose elements the loop `loop_node` joins, one in each round. The
    /// loop is taken to visit all elements that hold a thread. One that can end or skip a round
    /// early does not count.
    fn addLoopJoins(ctx: *AnalysisContext, loop_node: u32, cfg_node: ids.CfgNodeId, deferred: @FieldType(LoopJoin, "deferred")) !void {
        const tree = ctx.tree;
        const node: std.zig.Ast.Node.Index = @enumFromInt(loop_node);
        const body = if (tree.fullFor(node)) |loop| loop.ast.then_expr else if (tree.fullWhile(node)) |loop| loop.ast.then_expr else return;
        if (isLabeledBlock(tree, @intFromEnum(body))) return;
        for (tree.firstToken(body)..tree.lastToken(body)) |token| {
            switch (tree.tokenTag(@intCast(token))) {
                .keyword_break, .keyword_continue, .keyword_return, .keyword_try => return,
                else => {},
            }
        }
        var buffer: [2]std.zig.Ast.Node.Index = undefined;
        for (tree.blockStatements(&buffer, body) orelse &.{body}) |statement| {
            const method = threadMethod(tree, @intFromEnum(statement)) orelse continue;
            if (method.kind != .join) continue;
            const element = elementOf(ctx, method.base_node) orelse continue;
            if (element.loop_node != loop_node) continue;
            try ctx.loop_joins.append(ctx.allocator, .{ .container = element.container, .loop_node = loop_node, .cfg_node = cfg_node, .deferred = deferred });
        }
    }

    /// A `defer` that frees the memory of a local owner on every exit after it.
    const DeferredFree = struct {
        owner: ids.VarId,
        defer_node: u32,
        /// The block that the `defer` belongs to.
        block: TokenSpan,
    };

    /// Records `defer x.deinit();` and `defer _ = x.deinit();`, also as a statement of a block.
    fn collectDeferredFree(ctx: *AnalysisContext, defer_node: u32) !void {
        const tree = ctx.tree;
        const node: std.zig.Ast.Node.Index = @enumFromInt(defer_node);
        if (tree.nodeTag(node) != .@"defer") return;
        const body = tree.nodeData(node).node;
        if (isLabeledBlock(tree, @intFromEnum(body))) return;
        const block = enclosingBlock(tree, defer_node) orelse return;
        var buffer: [2]std.zig.Ast.Node.Index = undefined;
        for (tree.blockStatements(&buffer, body) orelse &.{body}) |statement| {
            const call_node = if (tree.nodeTag(statement) == .assign) tree.nodeData(statement).node_and_node[1] else statement;
            const call_info = resolveCallInfo(ctx, @intFromEnum(call_node)) orelse continue;
            if (!std.mem.eql(u8, call_info.method_name, "deinit")) continue;
            const owner = localOwner(ctx, call_info.base_node orelse continue) orelse continue;
            try ctx.deferred_frees.append(ctx.allocator, .{ .owner = owner, .defer_node = defer_node, .block = block });
        }
    }

    /// The `defer` that frees the memory of `origin` before the caller can use it: when the
    /// function returns after `node`, or already at the end of the block of the owner. A `defer`
    /// in another branch runs on another path.
    fn deferredFreeOf(ctx: *AnalysisContext, origin: Origin, node: u32) ?DeferredFree {
        const tree = ctx.tree;
        const owner = origin.owner orelse return null;
        for (ctx.deferred_frees.items) |free| {
            if (free.owner != owner) continue;
            const token = tree.firstToken(@enumFromInt(node));
            const is_covered = tree.firstToken(@enumFromInt(free.defer_node)) < token and token < free.block.end;
            const declared = ids.varIndex(owner);
            const is_past = free.block.start < declared and declared < free.block.end and free.block.end < token;
            if (is_covered or is_past) return free;
        }
        return null;
    }

    /// Why a value must not outlive the function.
    const Ending = union(enum) {
        /// It points into the frame; the token is where the origin is.
        frame: u32,
        /// It points into memory that a `defer` frees.
        freed: DeferredFree,

        fn token(self: Ending, tree: *const std.zig.Ast) u32 {
            return switch (self) {
                .frame => |origin_token| origin_token,
                .freed => |free| treeMainToken(tree, free.defer_node),
            };
        }
    };

    fn endingOf(ctx: *AnalysisContext, origin: Origin, escape_node: u32, value_node: u32) ?Ending {
        if (origin.kind == .stack) return .{ .frame = origin.token orelse treeMainToken(ctx.tree, value_node) };
        return .{ .freed = deferredFreeOf(ctx, origin, escape_node) orelse return null };
    }

    fn collectLoopJoin(ctx: *AnalysisContext, tag: @import("../ir.zig").IrTag, ast_node: u32, cfg_node: ids.CfgNodeId) !void {
        const tree = ctx.tree;
        const node: std.zig.Ast.Node.Index = @enumFromInt(ast_node);
        const body = switch (tag) {
            .loop_header => return addLoopJoins(ctx, ast_node, cfg_node, null),
            .defer_stmt => if (tree.nodeTag(node) == .@"defer") tree.nodeData(node).node else return,
            .errdefer_stmt => if (tree.nodeTag(node) == .@"errdefer") compat.errdeferData(tree.nodeData(node)).body_node else return,
            else => return,
        };
        if (isLabeledBlock(tree, @intFromEnum(body))) return;
        var buffer: [2]std.zig.Ast.Node.Index = undefined;
        for (tree.blockStatements(&buffer, body) orelse &.{body}) |statement| {
            try addLoopJoins(ctx, @intFromEnum(statement), cfg_node, .{ .node = ast_node, .on_error_only = tag == .errdefer_stmt });
        }
    }

    /// True when a thread that `site` puts into an array or list may run on after the function,
    /// or when its handle may be overwritten: no loop joins the elements on some path to the
    /// exit, or on the way back to a spawn that fills the same elements again.
    fn mayLoseElement(ctx: *AnalysisContext, cfg: *const Cfg, succs: []std.ArrayList(EdgeRef), sites: []const SpawnSite, site: SpawnSite, element: Element) !bool {
        const tree = ctx.tree;
        const allocator = ctx.allocator;
        // By node: reached in the rounds of the loop that fills the container, or after it.
        const visited = try allocator.alloc([2]bool, cfg.nodeCount());
        defer allocator.free(visited);
        @memset(visited, .{ false, false });
        const Step = struct { node: ids.CfgNodeId, left_loop: bool };
        var queue: std.ArrayList(Step) = .empty;
        defer queue.deinit(allocator);

        // An index that no loop counts with gives the same element in each round.
        const is_filled_again = runsAgainUnjoined(ctx, element.loop_node orelse site.call_node, element.container);
        var is_first = true;
        try queue.append(allocator, .{ .node = site.cfg_node, .left_loop = element.loop_node == null });
        while (queue.pop()) |step| {
            const current = step.node;
            if (current == cfg.exit) return true;
            const node = cfg.getNode(current) orelse continue;
            if (!is_first) {
                if (current == site.cfg_node and step.left_loop and is_filled_again) return true;
                for (sites) |other| {
                    if (other.cfg_node != current or other.call_node == site.call_node) continue;
                    const other_element = other.element orelse continue;
                    if (other_element.container == element.container and fillSameElements(ctx, element, other_element)) return true;
                }
                // A loop does not join the threads that it starts itself after the join.
                const is_joined = for (ctx.loop_joins.items) |join| {
                    if (join.cfg_node != current or join.container != element.container) continue;
                    if (join.deferred) |deferred| if (deferred.on_error_only) continue;
                    if (!containsNode(tree, join.loop_node, site.call_node)) break true;
                } else false;
                if (is_joined) continue;
            }

            for (succs[@intCast(ids.cfgIndex(current))].items) |succ| {
                const is_error = succ.kind == .try_error or succ.kind == .catch_error;
                // No thread is created when the spawn itself fails. In a later round, the threads
                // of the earlier ones exist.
                if (is_first and site.has_error_edge and is_error) continue;
                if (succ.to == cfg.exit) {
                    const exit_node = node.ir_node.ast_node;
                    const leaves_with_error = succ.kind == .try_error or (if (exit_node) |ast_node| returnsError(ctx, ast_node) else false);
                    if (isJoinedAtExit(ctx, element, site, exit_node, leaves_with_error)) continue;
                }
                const left_loop = step.left_loop or (succ.kind == .loop_exit and node.ir_node.ast_node == element.loop_node);
                const seen = &visited[@intCast(ids.cfgIndex(succ.to))][@intFromBool(left_loop)];
                if (seen.*) continue;
                seen.* = true;
                try queue.append(allocator, .{ .node = succ.to, .left_loop = left_loop });
            }
            is_first = false;
        }
        return false;
    }

    /// True unless the two are known to be different elements of one container.
    fn fillSameElements(ctx: *AnalysisContext, a: Element, b: Element) bool {
        const tree = ctx.tree;
        if (a.index) |index| if (b.index) |other| {
            // `threads[count]` in two places, with `count += 1;` in between.
            const is_same_variable = tree.nodeTag(index) == .identifier and tree.nodeTag(other) == .identifier and
                ctx.file.bindings.resolve(@intFromEnum(index)) == ctx.file.bindings.resolve(@intFromEnum(other));
            const first = @min(tree.nodeMainToken(index), tree.nodeMainToken(other));
            const last = @max(tree.nodeMainToken(index), tree.nodeMainToken(other));
            if (is_same_variable and isChanged(ctx, index, .step, first, last) and !isChanged(ctx, index, .assignment, first, last)) return false;
        };
        const range = elementRange(ctx, a) orelse return true;
        const other = elementRange(ctx, b) orelse return true;
        return !isAtMost(range.end, other.start) and !isAtMost(other.end, range.start);
    }

    /// The elements between two places in the container, when these are known.
    fn elementRange(ctx: *AnalysisContext, element: Element) ?struct { start: Bound, end: Bound } {
        const tree = ctx.tree;
        const container: std.zig.Ast.Node.Index = @enumFromInt(element.container_node);
        const index = element.index orelse {
            const slice = tree.fullSlice(container) orelse return .{ .start = .{ .number = 0 }, .end = .last };
            // A part of a part has its own numbers.
            if (tree.fullSlice(slice.ast.sliced) != null) return null;
            return .{
                .start = Bound.of(tree, slice.ast.start) orelse return null,
                .end = if (slice.ast.end.unwrap()) |end| Bound.of(tree, end) orelse return null else .last,
            };
        };
        if (tree.fullSlice(container) != null) return null;
        switch (Bound.of(tree, index) orelse return null) {
            .number => |number| return .{ .start = .{ .number = number }, .end = .{ .number = number + 1 } },
            .last => return null,
            .spelled => {},
        }
        const decl = ctx.file.declOf(@intFromEnum(index)) orelse return null;
        const input = iteratedBy(ctx, decl) orelse return null;
        if (tree.nodeTag(@enumFromInt(input)) != .for_range) return null;
        const start, const end = tree.nodeData(@enumFromInt(input)).node_and_opt_node;
        return .{
            .start = Bound.of(tree, start) orelse return null,
            .end = if (end.unwrap()) |node| Bound.of(tree, node) orelse return null else .last,
        };
    }

    /// A place between two elements.
    const Bound = union(enum) {
        number: u64,
        /// A bound with a value that only the program knows, by its name.
        spelled: []const u8,
        last,

        fn of(tree: *const std.zig.Ast, node: std.zig.Ast.Node.Index) ?Bound {
            switch (tree.nodeTag(node)) {
                .number_literal => switch (std.zig.parseNumberLiteral(tree.tokenSlice(tree.nodeMainToken(node)))) {
                    // An index at the end of the number range has no next one.
                    .int => |number| return if (number < std.math.maxInt(u64)) .{ .number = number } else null,
                    else => return null,
                },
                .identifier => return .{ .spelled = tree.tokenSlice(tree.nodeMainToken(node)) },
                else => return null,
            }
        }
    };

    fn isAtMost(a: Bound, b: Bound) bool {
        return switch (a) {
            .number => |number| b == .number and number <= b.number,
            .spelled => |name| b == .spelled and std.mem.eql(u8, name, b.spelled),
            .last => false,
        };
    }

    /// True when a `defer` or `errdefer` joins the elements on the way out from `exit_node`. A
    /// `defer` that comes after the spawn is met on the way.
    fn isJoinedAtExit(ctx: *AnalysisContext, element: Element, site: SpawnSite, exit_node: ?u32, is_error: bool) bool {
        for (ctx.loop_joins.items) |join| {
            if (join.container != element.container) continue;
            const deferred = join.deferred orelse continue;
            if (deferred.on_error_only) {
                if (is_error and deferCoversNode(ctx.tree, deferred.node, exit_node orelse continue)) return true;
            } else {
                // Every way to the exit leaves the block of the `defer`.
                if (deferCoversNode(ctx.tree, deferred.node, site.call_node)) return true;
            }
        }
        return false;
    }

    /// True for `return error.Failed;` and for the `return err;` of an error that a `catch` gives.
    fn returnsError(ctx: *AnalysisContext, ret_node: u32) bool {
        const tree = ctx.tree;
        const node: std.zig.Ast.Node.Index = @enumFromInt(ret_node);
        if (tree.nodeTag(node) != .@"return") return false;
        const value = tree.nodeData(node).opt_node.unwrap() orelse return false;
        if (tree.nodeTag(value) == .error_value) return true;
        if (tree.nodeTag(value) != .identifier) return false;
        const decl = ctx.file.declOf(@intFromEnum(value)) orelse return false;
        return decl.kind == .capture and tree.nodeTag(@enumFromInt(decl.node)) == .@"catch";
    }

    fn containsNode(tree: *const std.zig.Ast, outer: u32, inner: u32) bool {
        const token = tree.firstToken(@enumFromInt(inner));
        return tree.firstToken(@enumFromInt(outer)) <= token and token <= tree.lastToken(@enumFromInt(outer));
    }

    /// True for an expression inside another one, such as the `try` in `.{ try spawn(...) }` or in
    /// `if (c) try spawn(...) else null`, and false for the whole value of a statement.
    fn isPartOfValue(ctx: *AnalysisContext, expr_node: u32) !bool {
        const parent_map = try ast_walk.buildParentMap(ctx.allocator, ctx.tree);
        defer ctx.allocator.free(parent_map);
        var node = parent_map[expr_node];
        while (true) : (node = parent_map[node]) switch (ctx.tree.nodeTag(@enumFromInt(node))) {
            .grouped_expression, .@"try", .@"catch" => {},
            .simple_var_decl, .local_var_decl, .global_var_decl, .aligned_var_decl, .assign, .@"return" => return false,
            else => |tag| return !ast_walk.isBlockTag(tag),
        };
    }

    fn appendSpawnSite(
        spawn_sites: *std.ArrayList(SpawnSite),
        spawn_seen: *std.AutoHashMap(u32, usize),
        call_node: u32,
        cfg_node: ids.CfgNodeId,
        thread_var: ?ids.VarId,
        has_error_edge: bool,
        allocator: std.mem.Allocator,
    ) !void {
        if (spawn_seen.get(call_node)) |idx| {
            var site = &spawn_sites.items[idx];
            if (site.thread_var == null and thread_var != null) {
                site.thread_var = thread_var;
            }
            if (!site.has_error_edge and has_error_edge) {
                site.has_error_edge = true;
            }
            return;
        }
        const idx = spawn_sites.items.len;
        try spawn_seen.put(call_node, idx);
        try spawn_sites.append(allocator, .{
            .call_node = call_node,
            .cfg_node = cfg_node,
            .thread_var = thread_var,
            .has_error_edge = has_error_edge,
        });
    }

    fn handleThreadMethodCall(
        ctx: *AnalysisContext,
        call_node: u32,
        cfg_node: ids.CfgNodeId,
        join_nodes: *std.AutoHashMap(ids.VarId, std.ArrayList(ids.CfgNodeId)),
        detach_nodes: *std.AutoHashMap(ids.VarId, std.ArrayList(ids.CfgNodeId)),
        direct_join_spawns: *std.AutoHashMap(u32, void),
        direct_detach_spawns: *std.AutoHashMap(u32, void),
    ) !void {
        const tree = ctx.tree;
        const tags = tree.nodes.items(.tag);
        const method = threadMethod(tree, call_node) orelse return;
        const base_node = method.base_node;

        if (elementOf(ctx, base_node)) |element| {
            // One detached element is enough; a join counts in a loop only, see `LoopJoin`.
            if (method.kind == .detach) try appendVarNode(detach_nodes, element.container, cfg_node, ctx.allocator);
            return;
        }
        if (base_node < tags.len and tags[base_node] == .identifier) {
            const var_id = varOf(ctx, base_node) orelse return;
            if (method.kind == .join) {
                try appendVarNode(join_nodes, var_id, cfg_node, ctx.allocator);
            } else {
                try appendVarNode(detach_nodes, var_id, cfg_node, ctx.allocator);
            }
            return;
        }

        const base_call = unwrapCallNode(tree, base_node) orelse return;
        if (!isThreadSpawnCall(ctx, base_call)) return;
        if (method.kind == .join) {
            try direct_join_spawns.put(base_call, {});
        } else {
            try direct_detach_spawns.put(base_call, {});
        }
    }

    /// A `defer` runs its body on every exit from its scope, so a `join()` or `detach()` that
    /// the body calls unconditionally counts as a call at the `defer` statement itself: a path
    /// that passes the statement cannot leave the function without running the call. A path
    /// that leaves before the statement, such as a `try` between the spawn and the `defer`,
    /// does not pass it. An `errdefer` runs on error exits only and gives no such guarantee.
    ///
    /// The call must be a top-level statement of an unlabeled body: a labeled block can skip it
    /// with `break`, and the handler of a `catch` runs on failure only. The handle must be a
    /// `const`, because the `defer` reads it on scope exit and a reassigned `var` then holds
    /// another thread than the one the spawn started.
    fn handleDeferredThreadCalls(
        ctx: *AnalysisContext,
        defer_node: u32,
        cfg_node: ids.CfgNodeId,
        join_nodes: *std.AutoHashMap(ids.VarId, std.ArrayList(ids.CfgNodeId)),
        detach_nodes: *std.AutoHashMap(ids.VarId, std.ArrayList(ids.CfgNodeId)),
        direct_join_spawns: *std.AutoHashMap(u32, void),
        direct_detach_spawns: *std.AutoHashMap(u32, void),
    ) !void {
        const tree = ctx.tree;
        const tags = tree.nodes.items(.tag);
        if (defer_node >= tags.len or tags[defer_node] != .@"defer") return;
        const body: u32 = @intFromEnum(tree.nodes.items(.data)[defer_node].node);
        if (isLabeledBlock(tree, body)) return;

        var buffer: [2]std.zig.Ast.Node.Index = undefined;
        const stmts: []const u32 = ast_walk.blockStatements(tree, body, &buffer) orelse &.{body};
        for (stmts) |stmt| {
            if (stmt >= tags.len or !call_utils.isCallNode(tags[stmt])) continue;
            const call_node = stmt;
            if (!hasConstHandle(ctx, call_node)) continue;
            try handleThreadMethodCall(
                ctx,
                call_node,
                cfg_node,
                join_nodes,
                detach_nodes,
                direct_join_spawns,
                direct_detach_spawns,
            );
        }
    }

    fn isLabeledBlock(tree: *const std.zig.Ast, node: u32) bool {
        const tags = tree.nodes.items(.tag);
        if (node >= tags.len) return false;
        switch (tags[node]) {
            .block, .block_semicolon, .block_two, .block_two_semicolon => {},
            else => return false,
        }
        const lbrace = tree.nodes.items(.main_token)[node];
        return lbrace > 0 and tree.tokens.items(.tag)[lbrace - 1] == .colon;
    }

    /// True unless the call is a `join()` whose receiver is an identifier that does not name a
    /// `const`. A deferred `detach()` is kept for any handle: it only withholds the guarantee.
    fn hasConstHandle(ctx: *AnalysisContext, call_node: u32) bool {
        const tree = ctx.tree;
        const method = threadMethod(tree, call_node) orelse return true;
        if (method.kind == .detach) return true;
        if (method.base_node >= tree.nodes.len or tree.nodes.items(.tag)[method.base_node] != .identifier) return true;
        const decl = ctx.file.varDeclOf(method.base_node) orelse return false;
        return ctx.file.isConst(decl);
    }

    const ThreadMethod = struct {
        kind: enum { join, detach },
        base_node: u32,
    };

    fn threadMethod(tree: *const std.zig.Ast, call_node: u32) ?ThreadMethod {
        const tags = tree.nodes.items(.tag);
        const datas = tree.nodes.items(.data);
        const token_tags = tree.tokens.items(.tag);

        if (call_node >= tags.len) return null;
        if (!call_utils.isCallNode(tags[call_node])) return null;

        var call_buf: [1]std.zig.Ast.Node.Index = undefined;
        const full_call = tree.fullCall(&call_buf, @enumFromInt(call_node)) orelse return null;
        const callee_node: u32 = @intFromEnum(full_call.ast.fn_expr);
        if (callee_node >= tags.len) return null;
        if (tags[callee_node] != .field_access) return null;

        const field_access_data = datas[callee_node].node_and_token;
        const base_node = @intFromEnum(field_access_data[0]);
        const field_token = field_access_data[1];
        if (field_token >= token_tags.len or token_tags[field_token] != .identifier) return null;
        const field_name = tree.tokenSlice(field_token);

        if (std.mem.eql(u8, field_name, "join")) {
            return .{ .kind = .join, .base_node = base_node };
        }
        if (std.mem.eql(u8, field_name, "detach")) {
            return .{ .kind = .detach, .base_node = base_node };
        }
        return null;
    }

    fn spawnCallFromThreadMethod(ctx: *AnalysisContext, call_node: u32) ?u32 {
        const method = threadMethod(ctx.tree, call_node) orelse return null;
        const base_call = unwrapCallNode(ctx.tree, method.base_node) orelse return null;
        if (!isThreadSpawnCall(ctx, base_call)) return null;
        return base_call;
    }

    fn appendVarNode(
        map: *std.AutoHashMap(ids.VarId, std.ArrayList(ids.CfgNodeId)),
        var_id: ids.VarId,
        node: ids.CfgNodeId,
        allocator: std.mem.Allocator,
    ) !void {
        if (map.getPtr(var_id)) |list| {
            try list.append(allocator, node);
            return;
        }
        var list: std.ArrayList(ids.CfgNodeId) = .empty;
        try list.append(allocator, node);
        try map.put(var_id, list);
    }

    fn computeJoinGuarantees(
        ctx: *AnalysisContext,
        cfg: *const Cfg,
        spawn_sites: []const SpawnSite,
        join_nodes: *std.AutoHashMap(ids.VarId, std.ArrayList(ids.CfgNodeId)),
        detach_nodes: *std.AutoHashMap(ids.VarId, std.ArrayList(ids.CfgNodeId)),
        direct_join_spawns: *std.AutoHashMap(u32, void),
        direct_detach_spawns: *std.AutoHashMap(u32, void),
        results: *std.AutoHashMap(u32, bool),
    ) !void {
        const allocator = ctx.allocator;
        var succs = try buildSuccessorLists(allocator, cfg);
        defer deinitEdgeLists(allocator, &succs);

        for (spawn_sites) |site| {
            var guaranteed = false;
            if (direct_detach_spawns.get(site.call_node) != null) {
                guaranteed = false;
            } else if (direct_join_spawns.get(site.call_node) != null) {
                guaranteed = true;
            } else if (site.thread_var) |var_id| {
                if (detach_nodes.get(var_id) == null) {
                    if (site.element) |element| {
                        guaranteed = !try mayLoseElement(ctx, cfg, succs.items, spawn_sites, site, element);
                    } else if (join_nodes.get(var_id)) |list| {
                        guaranteed = isJoinGuaranteed(
                            allocator,
                            cfg,
                            succs.items,
                            site.cfg_node,
                            list.items,
                            site.has_error_edge,
                            runsAgainUnjoined(ctx, site.call_node, var_id),
                        );
                    }
                }
            }
            try results.put(site.call_node, guaranteed);
        }

        var join_iter = direct_join_spawns.keyIterator();
        while (join_iter.next()) |call_node| {
            if (results.get(call_node.*) == null) {
                try results.put(call_node.*, true);
            }
        }

        var detach_iter = direct_detach_spawns.keyIterator();
        while (detach_iter.next()) |call_node| {
            try results.put(call_node.*, false);
        }
    }

    fn runDataflow(
        allocator: std.mem.Allocator,
        ctx: *AnalysisContext,
        cfg: *const Cfg,
        spawn_join_guaranteed: *const std.AutoHashMap(u32, bool),
        diagnostics: *std.ArrayList(Diagnostic),
    ) CheckerError!void {
        const node_count = cfg.nodeCount();
        var out_states = try allocator.alloc(OriginState, node_count);
        defer {
            for (out_states) |*state| {
                state.deinit();
            }
            allocator.free(out_states);
        }

        for (out_states) |*state| {
            state.* = OriginState.init(allocator);
        }

        var succs = try buildSuccessorLists(allocator, cfg);
        defer deinitEdgeLists(allocator, &succs);

        var preds = try buildPredecessorLists(allocator, cfg);
        defer deinitNodeLists(allocator, &preds);

        // Nodes are visited in reverse postorder, so a node first sees the states of all its
        // forward predecessors. Visiting one before them would judge it on missing origins, and
        // a heap origin that is missing makes `&heap[i]` look stack-backed; through a loop's back
        // edge, such a stale stack origin would never be withdrawn.
        const order = try reversePostorder(allocator, cfg, succs.items);
        defer allocator.free(order);
        const pending = try allocator.alloc(bool, node_count);
        defer allocator.free(pending);
        @memset(pending, true);
        // The rules for addresses depend on what is known so far, so a node can take back what it
        // gave. After some visits its result is joined with the one before, which can only move
        // up a finite number of times.
        const max_free_visits = 16;
        const visits = try allocator.alloc(u32, node_count);
        defer allocator.free(visits);
        @memset(visits, 0);

        var reported: std.AutoHashMap(u64, void) = std.AutoHashMap(u64, void).init(allocator);
        defer reported.deinit();

        var changed = true;
        while (changed) {
            changed = false;
            for (order) |node_id| {
                const idx: usize = @intCast(ids.cfgIndex(node_id));
                if (!pending[idx]) continue;
                pending[idx] = false;

                var in_state = try mergePredStates(allocator, preds.items[idx].items, out_states);
                defer in_state.deinit();

                var new_out = try in_state.clone();
                defer new_out.deinit();

                const node = cfg.getNode(node_id) orelse continue;
                try applyTransfer(
                    allocator,
                    ctx,
                    node,
                    &in_state,
                    &new_out,
                    spawn_join_guaranteed,
                    diagnostics,
                    &reported,
                    .propagate,
                );

                visits[idx] +|= 1;
                if (visits[idx] > max_free_visits) try new_out.mergeWith(&out_states[idx]);
                if (!new_out.eql(&out_states[idx])) {
                    out_states[idx].deinit();
                    out_states[idx] = try new_out.clone();
                    for (succs.items[idx].items) |succ| {
                        pending[@intCast(ids.cfgIndex(succ.to))] = true;
                    }
                    changed = true;
                }
            }
        }

        // Escapes are judged on the converged states: a node visited early sees only part of
        // what reaches it, so reporting during propagation would act on incomplete origins.
        for (cfg.nodes.items) |node| {
            const idx: usize = @intCast(ids.cfgIndex(node.index));
            var in_state = try mergePredStates(allocator, preds.items[idx].items, out_states);
            defer in_state.deinit();

            var scratch_out = try in_state.clone();
            defer scratch_out.deinit();

            try applyTransfer(
                allocator,
                ctx,
                &node,
                &in_state,
                &scratch_out,
                spawn_join_guaranteed,
                diagnostics,
                &reported,
                .report,
            );
            try checkStoreSinks(
                allocator,
                ctx,
                .{ .cfg = cfg, .succs = succs.items, .cfg_node = node.index },
                &in_state,
                diagnostics,
                &reported,
            );
        }
    }

    /// Reverse postorder of the nodes reachable from the entry, followed by the unreachable ones.
    fn reversePostorder(allocator: std.mem.Allocator, cfg: *const Cfg, succs: []const std.ArrayList(EdgeRef)) ![]ids.CfgNodeId {
        const node_count = cfg.nodeCount();
        const visited = try allocator.alloc(bool, node_count);
        defer allocator.free(visited);
        @memset(visited, false);

        var postorder: std.ArrayList(ids.CfgNodeId) = .empty;
        defer postorder.deinit(allocator);

        const Frame = struct { node: ids.CfgNodeId, next_succ: usize };
        var stack: std.ArrayList(Frame) = .empty;
        defer stack.deinit(allocator);

        if (node_count > 0) {
            visited[@intCast(ids.cfgIndex(cfg.entry))] = true;
            try stack.append(allocator, .{ .node = cfg.entry, .next_succ = 0 });
        }
        while (stack.items.len > 0) {
            const frame = &stack.items[stack.items.len - 1];
            const out_edges = succs[@intCast(ids.cfgIndex(frame.node))].items;
            if (frame.next_succ < out_edges.len) {
                const succ = out_edges[frame.next_succ].to;
                frame.next_succ += 1;
                const succ_idx: usize = @intCast(ids.cfgIndex(succ));
                if (!visited[succ_idx]) {
                    visited[succ_idx] = true;
                    try stack.append(allocator, .{ .node = succ, .next_succ = 0 });
                }
            } else {
                try postorder.append(allocator, frame.node);
                _ = stack.pop();
            }
        }

        const order = try allocator.alloc(ids.CfgNodeId, node_count);
        var len: usize = 0;
        var i = postorder.items.len;
        while (i > 0) {
            i -= 1;
            order[len] = postorder.items[i];
            len += 1;
        }
        for (cfg.nodes.items) |node| {
            if (visited[@intCast(ids.cfgIndex(node.index))]) continue;
            order[len] = node.index;
            len += 1;
        }
        std.debug.assert(len == node_count);
        return order;
    }

    fn mergePredStates(
        allocator: std.mem.Allocator,
        pred_nodes: []const ids.CfgNodeId,
        out_states: []OriginState,
    ) !OriginState {
        if (pred_nodes.len == 0) {
            return OriginState.init(allocator);
        }
        const first_idx: usize = @intCast(ids.cfgIndex(pred_nodes[0]));
        var merged = try out_states[first_idx].clone();
        for (pred_nodes[1..]) |pred| {
            const idx: usize = @intCast(ids.cfgIndex(pred));
            try merged.mergeWith(&out_states[idx]);
        }
        return merged;
    }

    const TransferPhase = enum { propagate, report };

    fn applyTransfer(
        allocator: std.mem.Allocator,
        ctx: *AnalysisContext,
        node: *const @import("../cfg.zig").CfgNode,
        in_state: *const OriginState,
        out_state: *OriginState,
        spawn_join_guaranteed: *const std.AutoHashMap(u32, bool),
        diagnostics: *std.ArrayList(Diagnostic),
        reported: *std.AutoHashMap(u64, void),
        phase: TransferPhase,
    ) CheckerError!void {
        const ir_node = node.ir_node;
        const ast_node = ir_node.ast_node orelse return;
        const tree = ctx.tree;
        const datas = tree.nodes.items(.data);

        switch (ir_node.tag) {
            .var_decl => {
                const full = tree.fullVarDecl(@enumFromInt(ast_node)) orelse return;
                const init_node = full.ast.init_node.unwrap() orelse return;
                const init_idx = @intFromEnum(init_node);
                const name_token = full.ast.mut_token + 1;
                const token_tags = tree.tokens.items(.tag);
                if (name_token >= token_tags.len or token_tags[name_token] != .identifier) return;
                var value: std.ArrayList(FieldOrigin) = .empty;
                defer value.deinit(allocator);
                const declared = if (full.ast.type_node.unwrap()) |type_node| ctx.file.expr(@intFromEnum(type_node)) else null;
                try collectValue(ctx, in_state, init_idx, .{ .result_type = declared, .depth = ctx.helper_depth, .is_variable = true }, &value);
                try out_state.assign(Path.root(ids.varId(name_token)), value.items);
            },
            .assign => {
                const pair = datas[ast_node].node_and_node;
                const lhs_node = @intFromEnum(pair[0]);
                const rhs_node = @intFromEnum(pair[1]);
                const target = try assignTarget(ctx, lhs_node) orelse return;
                var value: std.ArrayList(FieldOrigin) = .empty;
                defer value.deinit(allocator);
                try collectValue(ctx, in_state, rhs_node, .{ .result_type = ctx.file.expr(lhs_node).declaredType(), .depth = ctx.helper_depth }, &value);
                if (originOfIndirectRead(ctx, in_state, lhs_node)) |held| {
                    // The old value is what the pointee held there. The state would supply the
                    // origin of the pointer instead, in which the new value could get lost.
                    for (value.items) |*part| {
                        if (!part.rel.isAllocated()) part.origin = mergeOrigin(part.origin, held);
                    }
                    try out_state.assign(target.path, value.items);
                } else if (target.strong) {
                    try out_state.assign(target.path, value.items);
                } else {
                    try out_state.assignWeak(target.path, value.items);
                }
            },
            .call => {
                if (phase == .propagate) return applyContainerStore(ctx, ast_node, in_state, out_state);
                try checkCallEscapes(
                    allocator,
                    ctx,
                    ast_node,
                    in_state,
                    spawn_join_guaranteed,
                    diagnostics,
                    reported,
                );
                if (spawnCallFromThreadMethod(ctx, ast_node)) |spawn_call| {
                    try checkCallEscapes(
                        allocator,
                        ctx,
                        spawn_call,
                        in_state,
                        spawn_join_guaranteed,
                        diagnostics,
                        reported,
                    );
                }
            },
            .try_expr, .catch_expr => {
                if (unwrapCallNode(tree, ast_node)) |call_node| {
                    if (phase == .propagate) return applyContainerStore(ctx, call_node, in_state, out_state);
                    try checkCallEscapes(
                        allocator,
                        ctx,
                        call_node,
                        in_state,
                        spawn_join_guaranteed,
                        diagnostics,
                        reported,
                    );
                    if (spawnCallFromThreadMethod(ctx, call_node)) |spawn_call| {
                        try checkCallEscapes(
                            allocator,
                            ctx,
                            spawn_call,
                            in_state,
                            spawn_join_guaranteed,
                            diagnostics,
                            reported,
                        );
                    }
                }
            },
            .ret => {
                if (phase == .propagate) return;
                try checkReturnEscape(
                    allocator,
                    ctx,
                    ast_node,
                    in_state,
                    diagnostics,
                    reported,
                );
            },
            else => {},
        }
    }

    /// What a method of a local container changes: `list.append(fba.allocator(), &x)` may leave
    /// the items of `list` in the memory of the allocator, and one of them points to `x`. The old
    /// origins stay possible as well.
    fn applyContainerStore(ctx: *AnalysisContext, call_node: u32, in_state: *const OriginState, out_state: *OriginState) CheckerError!void {
        const call = ctx.file.expr(call_node);
        const call_info = resolveCallInfo(ctx, call_node) orelse return;
        if (std_models.grownContainer(call)) |container| {
            const gpa = call_utils.callParam(ctx.tree, call_node, 0) orelse return;
            const memory = try memoryOf(ctx, in_state, gpa, ctx.helper_depth);
            // Only memory that ends with the function matters.
            if (memory.kind == .stack or memory.owner != null) {
                if (try assignTarget(ctx, container.node)) |target| {
                    try out_state.assignWeak(target.path, &.{.{ .rel = .{}, .origin = memory }});
                }
            }
        }

        var indices_buffer: [2]u32 = undefined;
        const container_node = call_info.base_node orelse return;
        const stored_params = stdContainerStoredParams(ctx, call_info, &indices_buffer) orelse return;
        if (!keepsElements(ctx, container_node)) return;
        var parts: std.ArrayList(FieldOrigin) = .empty;
        defer parts.deinit(ctx.allocator);
        for (stored_params) |index| {
            const stored_node = call_utils.callParam(ctx.tree, call_node, index) orelse continue;
            parts.clearRetainingCapacity();
            try collectValue(ctx, in_state, stored_node, .{ .depth = ctx.helper_depth }, &parts);
            const matters = for (parts.items) |part| {
                if (part.origin.kind == .stack or part.origin.owner != null) break true;
            } else false;
            if (!matters) continue;
            _ = try ctx.field_names.intern("items");
            const path = elementsPath(ctx, ctx.file.expr(container_node)) orelse continue;
            try out_state.assignWeak(path, parts.items);
        }
    }

    fn checkCallEscapes(
        allocator: std.mem.Allocator,
        ctx: *AnalysisContext,
        call_node: u32,
        state: *const OriginState,
        spawn_join_guaranteed: *const std.AutoHashMap(u32, bool),
        diagnostics: *std.ArrayList(Diagnostic),
        reported: *std.AutoHashMap(u64, void),
    ) CheckerError!void {
        const call_info = resolveCallInfo(ctx, call_node) orelse return;
        const match = resolveEscapeMatch(ctx, call_info) orelse return;

        // A capture into the receiver is judged by `checkReceiverEscape`, which needs the CFG.
        if (match.captures_into == .@"return" or match.captures_into == .receiver) {
            return;
        }

        for (match.param_indices) |param_index| {
            const param_node = call_utils.callParam(ctx.tree, call_info.call_node, @intCast(param_index)) orelse continue;
            const origin = try originOfExpr(ctx, state, param_node, ctx.helper_depth);
            if (origin.kind != .stack) continue;

            if (match.captures_into == .thread and match.is_thread_spawn) {
                if (spawn_join_guaranteed.get(call_node)) |guaranteed| {
                    if (guaranteed) continue;
                }
            }

            const ending: Ending = .{ .frame = origin.token orelse treeMainToken(ctx.tree, param_node) };
            const report_key = reportKey(call_node, ending.token(ctx.tree));
            if (reported.get(report_key) != null) continue;
            try reported.put(report_key, {});

            try emitStackEscapeDiagnostic(
                allocator,
                ctx,
                call_node,
                ending,
                match.captures_into,
                diagnostics,
            );
        }
    }

    fn checkReturnEscape(
        allocator: std.mem.Allocator,
        ctx: *AnalysisContext,
        ret_node: u32,
        state: *const OriginState,
        diagnostics: *std.ArrayList(Diagnostic),
        reported: *std.AutoHashMap(u64, void),
    ) CheckerError!void {
        const tree = ctx.tree;
        const tags = tree.nodes.items(.tag);
        const datas = tree.nodes.items(.data);

        if (ret_node >= tags.len) return;
        if (tags[ret_node] != .@"return") return;

        const expr_opt = datas[ret_node].opt_node.unwrap() orelse return;
        const expr_node = @intFromEnum(expr_opt);
        const origin = try mergedValue(ctx, state, expr_node, .{ .result_type = declaredReturnType(ctx), .depth = ctx.helper_depth });
        const ending = endingOf(ctx, origin, ret_node, expr_node) orelse return;
        const report_key = reportKey(ret_node, ending.token(tree));
        if (reported.get(report_key) != null) return;
        try reported.put(report_key, {});

        try emitStackEscapeDiagnostic(
            allocator,
            ctx,
            ret_node,
            ending,
            .@"return",
            diagnostics,
        );
    }

    fn declaredReturnType(ctx: *AnalysisContext) ?types.Expr {
        var buffer: [1]std.zig.Ast.Node.Index = undefined;
        const proto = ctx.tree.fullFnProto(&buffer, @enumFromInt(ctx.fn_node)) orelse return null;
        return ctx.file.expr(@intFromEnum(proto.ast.return_type.unwrap() orelse return null));
    }

    fn emitStackEscapeDiagnostic(
        allocator: std.mem.Allocator,
        ctx: *AnalysisContext,
        capture_node: u32,
        ending: Ending,
        capture_kind: EscapeCapture,
        diagnostics: *std.ArrayList(Diagnostic),
    ) CheckerError!void {
        const tree = ctx.tree;
        const main_tokens = tree.nodes.items(.main_token);
        const token_tags = tree.tokens.items(.tag);
        if (capture_node >= main_tokens.len) return;
        const capture_token = main_tokens[capture_node];
        if (capture_token >= token_tags.len) return;
        try emitEscapeAtToken(allocator, ctx, capture_token, ending, captureDescription(capture_kind), diagnostics);
    }

    fn emitEscapeAtToken(
        allocator: std.mem.Allocator,
        ctx: *AnalysisContext,
        capture_token: u32,
        ending: Ending,
        capture_desc: []const u8,
        diagnostics: *std.ArrayList(Diagnostic),
    ) CheckerError!void {
        const capture_range = ctx.src.rangeAtToken(capture_token) catch |err| {
            log.warn("failed to map capture location: {}", .{err});
            return;
        };

        const origin_range = ctx.src.rangeAtToken(ending.token(ctx.tree)) catch |err| {
            log.warn("failed to map origin location: {}", .{err});
            return;
        };

        const start = origin_range.start;
        const message = switch (ending) {
            .frame => try std.fmt.allocPrint(
                allocator,
                "Stack-backed value escapes via {s}, origin at {d}:{d}.",
                .{ capture_desc, start.line, start.column },
            ),
            .freed => |free| try std.fmt.allocPrint(
                allocator,
                "Memory of '{s}' escapes via {s}, but the 'defer' at {d}:{d} frees it.",
                .{ ctx.tree.tokenSlice(ids.varIndex(free.owner)), capture_desc, start.line, start.column },
            ),
        };
        defer allocator.free(message);

        const diag = try Diagnostic.initWithRelated(
            allocator,
            ctx.src.getFilePath(),
            "stack-escape-engine",
            .err,
            message,
            capture_range,
            origin_range,
        );
        try diagnostics.append(allocator, diag);
    }

    fn captureDescription(kind: EscapeCapture) []const u8 {
        return switch (kind) {
            .@"return" => "return value",
            .receiver => "receiver",
            .global => "global",
            .thread => "thread",
        };
    }

    fn resolveEscapeMatch(ctx: *AnalysisContext, call_info: CallInfo) ?EscapeMatch {
        const is_thread_spawn = isThreadSpawnFqn(call_info.fqn);
        if (ctx.config) |config| {
            if (config.matchEscapeModel(call_info.method_name, receiverTypeName(ctx, config.escape_models, call_info), call_info.fqn)) |model| {
                return .{
                    .param_indices = model.param_indices,
                    .captures_into = model.captures_into,
                    .is_thread_spawn = is_thread_spawn,
                };
            }
        }

        if (call_info.fqn) |fqn| {
            if (std.mem.eql(u8, fqn, "std.process.Child.init")) {
                return .{ .param_indices = &.{0}, .captures_into = .@"return", .is_thread_spawn = false };
            }
            if (is_thread_spawn) {
                return .{ .param_indices = &.{2}, .captures_into = .thread, .is_thread_spawn = true };
            }
        }

        if (views.stdView(ctx.file.expr(call_info.call_node))) |view| {
            return .{ .param_indices = view.param_indices, .captures_into = .@"return", .is_thread_spawn = false };
        }

        return null;
    }

    fn resolveCallInfo(ctx: *AnalysisContext, call_node: u32) ?CallInfo {
        return call_utils.resolveCall(ctx.tree, call_node, ctx.fqn_buffer);
    }

    /// The receiver type to compare with `models`, or null when none of them asks for it.
    fn receiverTypeName(ctx: *AnalysisContext, models: anytype, call_info: CallInfo) ?[]const u8 {
        if (!Config.comparesReceiver(models, call_info.method_name)) return null;
        return ctx.file.expr(call_info.base_node orelse return null).receiverTypeName();
    }

    fn isThreadSpawnCall(ctx: *AnalysisContext, call_node: u32) bool {
        const call_info = resolveCallInfo(ctx, call_node) orelse return false;
        return isThreadSpawnFqn(call_info.fqn);
    }

    fn isThreadSpawnFqn(fqn: ?[]const u8) bool {
        if (fqn) |name| {
            return std.mem.eql(u8, name, "std.Thread.spawn");
        }
        return false;
    }

    fn unwrapCallNode(tree: *const std.zig.Ast, expr_node: u32) ?u32 {
        const tags = tree.nodes.items(.tag);
        const datas = tree.nodes.items(.data);

        if (expr_node >= tags.len) return null;
        return switch (tags[expr_node]) {
            .call, .call_comma, .call_one, .call_one_comma => expr_node,
            .@"try" => unwrapCallNode(tree, @intFromEnum(datas[expr_node].node)),
            .@"catch" => blk: {
                const pair = datas[expr_node].node_and_node;
                if (unwrapCallNode(tree, @intFromEnum(pair[0]))) |call_node| {
                    break :blk call_node;
                }
                break :blk unwrapCallNode(tree, @intFromEnum(pair[1]));
            },
            .grouped_expression, .unwrap_optional => unwrapCallNode(tree, @intFromEnum(datas[expr_node].node_and_token[0])),
            else => null,
        };
    }

    fn originOfExpr(ctx: *AnalysisContext, state: *const OriginState, expr_node: u32, depth: u32) std.mem.Allocator.Error!Origin {
        const tree = ctx.tree;
        const tags = tree.nodes.items(.tag);
        const datas = tree.nodes.items(.data);

        if (expr_node >= tags.len) return Origin.unknown();
        if (isPointerFree(ctx, expr_node)) return Origin.unknown();

        switch (tags[expr_node]) {
            .identifier => return originFromIdentifier(ctx, state, expr_node),
            .number_literal,
            .char_literal,
            .string_literal,
            .multiline_string_literal,
            .enum_literal,
            .error_value,
            => return .{ .kind = .static, .token = treeMainToken(tree, expr_node) },
            .address_of => {
                const child = @intFromEnum(datas[expr_node].node);
                return originFromAddressOf(ctx, state, expr_node, child, depth);
            },
            .array_init,
            .array_init_comma,
            .array_init_one,
            .array_init_one_comma,
            .array_init_dot,
            .array_init_dot_comma,
            .array_init_dot_two,
            .array_init_dot_two_comma,
            .struct_init,
            .struct_init_comma,
            .struct_init_one,
            .struct_init_one_comma,
            .struct_init_dot,
            .struct_init_dot_comma,
            .struct_init_dot_two,
            .struct_init_dot_two_comma,
            => return originFromAggregate(ctx, state, expr_node, depth),
            .grouped_expression, .unwrap_optional => {
                const child = @intFromEnum(datas[expr_node].node_and_token[0]);
                return originOfExpr(ctx, state, child, depth);
            },
            .slice, .slice_open, .slice_sentinel => {
                const slice = tree.fullSlice(@enumFromInt(expr_node)) orelse return Origin.unknown();
                const sliced: u32 = @intFromEnum(slice.ast.sliced);
                var origin = try originOfStorage(ctx, state, sliced, depth);
                if (listOfItems(ctx, sliced)) |list| origin.owner = localOwner(ctx, list) orelse origin.owner;
                return origin;
            },
            .array_access => {
                const pair = datas[expr_node].node_and_node;
                // New memory holds only what was stored into it, wherever it lies.
                if (storedElement(ctx, expr_node)) |element| {
                    return state.storedBehind(element.path, element.outer_len);
                }
                // The owner of the memory does not own what an element points to.
                var origin = try originOfExpr(ctx, state, @intFromEnum(pair[0]), depth);
                origin.owner = null;
                return origin;
            },
            .field_access => return originFromFieldAccess(ctx, state, expr_node, depth),
            .@"try" => return originOfExpr(ctx, state, @intFromEnum(datas[expr_node].node), depth),
            .@"catch", .@"orelse" => {
                const pair = datas[expr_node].node_and_node;
                const left = try originOfExpr(ctx, state, @intFromEnum(pair[0]), depth);
                const right = try originOfExpr(ctx, state, @intFromEnum(pair[1]), depth);
                return mergeOrigin(left, right);
            },
            .builtin_call, .builtin_call_comma, .builtin_call_two, .builtin_call_two_comma => {
                if (type_exprs.builtinCallName(tree, expr_node)) |name| {
                    if (std.mem.eql(u8, name, "@as")) {
                        var buf: [2]std.zig.Ast.Node.Index = undefined;
                        const params = tree.builtinCallParams(&buf, @enumFromInt(expr_node)) orelse return Origin.unknown();
                        if (params.len < 2) return Origin.unknown();
                        return originOfExpr(ctx, state, @intFromEnum(params[1]), depth);
                    }
                    if (std.mem.eql(u8, name, "@ptrCast")) {
                        var buf: [2]std.zig.Ast.Node.Index = undefined;
                        const params = tree.builtinCallParams(&buf, @enumFromInt(expr_node)) orelse return Origin.unknown();
                        if (params.len < 1) return Origin.unknown();
                        return originOfExpr(ctx, state, @intFromEnum(params[0]), depth);
                    }
                }
                return Origin.unknown();
            },
            .call, .call_comma, .call_one, .call_one_comma => return mergedValue(ctx, state, expr_node, .{ .depth = depth }),
            .@"switch", .switch_comma => return originFromSwitch(ctx, state, expr_node, depth),
            .@"if", .if_simple => {
                const full_if = tree.fullIf(@enumFromInt(expr_node)) orelse return Origin.unknown();
                const then_origin = try originOfExpr(ctx, state, @intFromEnum(full_if.ast.then_expr), depth);
                const else_expr = full_if.ast.else_expr.unwrap() orelse return then_origin;
                return mergeOrigin(then_origin, try originOfExpr(ctx, state, @intFromEnum(else_expr), depth));
            },
            else => return Origin.unknown(),
        }
    }

    /// True when the value of `expr_node` is known to hold no pointer, so that it has no origin.
    fn isPointerFree(ctx: *AnalysisContext, expr_node: u32) bool {
        const expr = ctx.file.expr(expr_node);
        if (expr.isPointerFreeRead()) return true;
        const value_type = expr.valueType() orelse return false;
        return value_type.shape() == .pointer_free;
    }

    /// The declared type of the field that `value_node` initializes in a literal of the type
    /// `literal_type`.
    fn initializedFieldType(ctx: *AnalysisContext, literal_type: ?types.Expr, value_node: u32) ?types.Expr {
        const container = (literal_type orelse return null).payloadType().container() orelse return null;
        const name_token = types.structInitFieldNameToken(ctx.tree, value_node) orelse return null;
        return container.fieldType(identifierName(ctx.tree, name_token) orelse return null);
    }

    /// Origin of the memory that `expr_node` refers to when it is not storage in this frame:
    /// for a tracked pointer, slice or field, the origin held at its own path, not that of what
    /// was stored through it.
    fn originOfReferent(ctx: *AnalysisContext, state: *const OriginState, expr_node: u32, depth: u32) std.mem.Allocator.Error!Origin {
        if (readPath(ctx, expr_node)) |path| {
            if (innerPointerLength(ctx, expr_node)) |len| {
                // An element or a field that is no pointer lies in the memory of the pointer that
                // it is reached through.
                const expr = ctx.file.expr(expr_node);
                if (expr.declaredType() != null and !expr.isIndirect()) return state.effective(path.prefix(len));
                return state.storedBehind(path, len);
            }
            if (state.tracksVar(path.var_id)) return state.effective(path);
        }
        return originOfExpr(ctx, state, expr_node, depth);
    }

    fn originFromIdentifier(ctx: *AnalysisContext, state: *const OriginState, ident_node: u32) Origin {
        if (varOf(ctx, ident_node)) |var_id| {
            if (state.tracksVar(var_id)) return state.valueAt(Path.root(var_id));
        }

        if (ctx.known.isNamedConstant(ident_node)) {
            return .{ .kind = .static, .token = treeMainToken(ctx.tree, ident_node) };
        }

        return Origin.unknown();
    }

    fn originFromAddressOf(
        ctx: *AnalysisContext,
        state: *const OriginState,
        address_node: u32,
        child_node: u32,
        depth: u32,
    ) std.mem.Allocator.Error!Origin {
        const tree = ctx.tree;
        const tags = tree.nodes.items(.tag);
        const datas = tree.nodes.items(.data);

        if (child_node >= tags.len) return Origin.unknown();
        switch (tags[child_node]) {
            .array_init,
            .array_init_comma,
            .array_init_one,
            .array_init_one_comma,
            .array_init_dot,
            .array_init_dot_comma,
            .array_init_dot_two,
            .array_init_dot_two_comma,
            => {
                if (ctx.known.isLiteral(child_node)) {
                    return .{ .kind = .static, .token = treeMainToken(tree, address_node) };
                }
                return .{ .kind = .stack, .token = treeMainToken(tree, address_node) };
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
                if (ctx.known.isLiteral(child_node)) {
                    return .{ .kind = .static, .token = treeMainToken(tree, address_node) };
                }
                return .{ .kind = .stack, .token = treeMainToken(tree, address_node) };
            },
            .identifier => {
                if (ctx.known.isStaticConst(child_node) or ctx.known.isConstLocal(child_node) or ctx.known.isComptimeLocal(child_node)) {
                    return .{ .kind = .static, .token = treeMainToken(tree, address_node) };
                }
                if (ctx.file.isLocalOf(child_node, ctx.fn_node)) {
                    return .{ .kind = .stack, .token = treeMainToken(tree, address_node) };
                }
                return Origin.unknown();
            },
            .field_access => {
                const base_node = @intFromEnum(datas[child_node].node_and_token[0]);
                if (ctx.known.isStaticConst(base_node) or ctx.file.expr(base_node).isTypeValued() or ctx.known.isConstLocalProjection(base_node, true)) {
                    return .{ .kind = .static, .token = treeMainToken(tree, address_node) };
                }
                if (isFrameStorage(ctx, state, base_node, .field)) {
                    return .{ .kind = .stack, .token = treeMainToken(tree, address_node) };
                }
                const base_origin = try originOfReferent(ctx, state, base_node, depth);
                return switch (base_origin.kind) {
                    .stack => .{ .kind = .stack, .token = treeMainToken(tree, address_node) },
                    .static => .{ .kind = .static, .token = treeMainToken(tree, address_node) },
                    else => Origin.unknown(),
                };
            },
            .array_access => {
                const pair = datas[child_node].node_and_node;
                const base_node = @intFromEnum(pair[0]);
                if (ctx.known.isStaticConst(base_node) or ctx.known.isConstLocalProjection(base_node, true)) {
                    return .{ .kind = .static, .token = treeMainToken(tree, address_node) };
                }
                if (isFrameStorage(ctx, state, base_node, .element)) {
                    return .{ .kind = .stack, .token = treeMainToken(tree, address_node) };
                }
                const base_origin = try originOfReferent(ctx, state, base_node, depth);
                return switch (base_origin.kind) {
                    .stack => .{ .kind = .stack, .token = treeMainToken(tree, address_node) },
                    .static => .{ .kind = .static, .token = treeMainToken(tree, address_node) },
                    else => Origin.unknown(),
                };
            },
            else => {
                const inner_origin = try originOfExpr(ctx, state, child_node, depth);
                return switch (inner_origin.kind) {
                    .static => .{ .kind = .static, .token = treeMainToken(tree, address_node) },
                    .stack => .{ .kind = .stack, .token = treeMainToken(tree, address_node) },
                    else => Origin.unknown(),
                };
            },
        }
    }

    fn originFromAggregate(ctx: *AnalysisContext, state: *const OriginState, expr_node: u32, depth: u32) std.mem.Allocator.Error!Origin {
        const tree = ctx.tree;
        const tags = tree.nodes.items(.tag);

        if (expr_node >= tags.len) return Origin.unknown();
        switch (tags[expr_node]) {
            .struct_init,
            .struct_init_comma,
            .struct_init_one,
            .struct_init_one_comma,
            .struct_init_dot,
            .struct_init_dot_comma,
            .struct_init_dot_two,
            .struct_init_dot_two_comma,
            => return originFromStructInit(ctx, state, expr_node, depth),
            .array_init,
            .array_init_comma,
            .array_init_one,
            .array_init_one_comma,
            .array_init_dot,
            .array_init_dot_comma,
            .array_init_dot_two,
            .array_init_dot_two_comma,
            => return originFromArrayInit(ctx, state, expr_node, depth),
            else => return Origin.unknown(),
        }
    }

    fn originFromStructInit(ctx: *AnalysisContext, state: *const OriginState, expr_node: u32, depth: u32) std.mem.Allocator.Error!Origin {
        const tree = ctx.tree;
        var buf: [2]std.zig.Ast.Node.Index = undefined;
        const struct_init = tree.fullStructInit(&buf, @enumFromInt(expr_node)) orelse return Origin.unknown();

        const literal_type = ctx.file.expr(expr_node).valueType();
        var combined = Origin.unknown();
        var has_any = false;
        for (struct_init.ast.fields) |value_node| {
            if (initializedFieldType(ctx, literal_type, @intFromEnum(value_node))) |field_type| {
                if (field_type.shape() == .pointer_free) continue;
            }
            const origin = try originOfExpr(ctx, state, @intFromEnum(value_node), depth);
            combined = if (!has_any) origin else mergeOrigin(combined, origin);
            has_any = true;
        }

        return if (has_any) combined else Origin.unknown();
    }

    fn originFromArrayInit(ctx: *AnalysisContext, state: *const OriginState, expr_node: u32, depth: u32) std.mem.Allocator.Error!Origin {
        const tree = ctx.tree;
        var buf: [2]std.zig.Ast.Node.Index = undefined;
        const array_init = tree.fullArrayInit(&buf, @enumFromInt(expr_node)) orelse return Origin.unknown();

        var combined = Origin.unknown();
        var has_any = false;
        for (array_init.ast.elements) |elem| {
            const origin = try originOfExpr(ctx, state, @intFromEnum(elem), depth);
            combined = if (!has_any) origin else mergeOrigin(combined, origin);
            has_any = true;
        }

        return if (has_any) combined else Origin.unknown();
    }

    fn originFromSwitch(ctx: *AnalysisContext, state: *const OriginState, expr_node: u32, depth: u32) std.mem.Allocator.Error!Origin {
        const tree = ctx.tree;
        const full_switch = tree.switchFull(@enumFromInt(expr_node));

        var combined = Origin.unknown();
        var has_any = false;
        for (full_switch.ast.cases) |case_node| {
            const full_case = tree.fullSwitchCase(case_node) orelse continue;
            const origin = try originOfExpr(ctx, state, @intFromEnum(full_case.ast.target_expr), depth);
            combined = if (!has_any) origin else mergeOrigin(combined, origin);
            has_any = true;
        }

        return if (has_any) combined else Origin.unknown();
    }

    /// The merged origin of all parts of a value.
    fn mergedValue(ctx: *AnalysisContext, state: *const OriginState, expr_node: u32, place: Place) std.mem.Allocator.Error!Origin {
        var parts: std.ArrayList(FieldOrigin) = .empty;
        defer parts.deinit(ctx.allocator);
        try collectValue(ctx, state, expr_node, place, &parts);
        var origin = Origin.unknown();
        for (parts.items) |part| origin = mergeOrigin(origin, part.origin);
        return origin;
    }

    /// Appends what the result of a call holds: of an escape model or a resource model of the
    /// config, of a modeled function of the standard library, or as the body of the called
    /// function tells.
    fn collectCall(ctx: *AnalysisContext, state: *const OriginState, call_node: u32, place: Place, out: *std.ArrayList(FieldOrigin)) std.mem.Allocator.Error!void {
        const allocator = ctx.allocator;
        const call = ctx.file.expr(call_node);
        if (isPointerFree(ctx, call_node)) return out.append(allocator, .{ .rel = place.rel, .origin = Origin.unknown() });

        var parts = std_models.resultParts(call, place.result_type);
        var is_heap = false;
        var is_dupe = false;
        if (resolveCallInfo(ctx, call_node)) |call_info| {
            if (resolveEscapeMatch(ctx, call_info)) |escape| {
                if (escape.captures_into == .@"return") {
                    const origin = try originFromCapturedArgs(ctx, state, call_info, escape.param_indices, place.depth);
                    return out.append(allocator, .{ .rel = place.rel, .origin = origin });
                }
            }
            is_heap = isModeledAllocation(ctx, call_info);
            is_dupe = allocator_utils.isDupeMethod(call_info.method_name);
            // An allocator whose type is not known is recognized by its name. That tells that the
            // call allocates, not where the memory lies.
            if (parts == null and allocator_utils.isAllocatingMethod(call_info.method_name)) {
                if (call_info.base_node) |base_node| {
                    if (isAllocator(ctx, base_node)) parts = &.{.{ .from = .receiver, .what = .memory }};
                }
            }
        }

        if (is_heap) {
            try out.append(allocator, .{ .rel = place.rel, .origin = heapOrigin(ctx, call_node) });
        } else if (parts) |known| {
            try collectParts(ctx, state, call, known, place, out);
        } else {
            return collectCallResult(ctx, state, call, place, out);
        }

        // The copy itself is new memory; its elements may still point into the frame.
        if (!is_dupe) return;
        const elements = try originOfCopiedElements(ctx, state, call_node, place.depth);
        if (elements.kind != .stack) return;
        const element_rel = place.rel.child(element_field);
        try out.append(allocator, .{ .rel = element_rel orelse place.rel, .origin = elements, .weak = element_rel == null });
    }

    fn heapOrigin(ctx: *AnalysisContext, node: u32) Origin {
        return .{ .kind = .heap, .token = treeMainToken(ctx.tree, node) };
    }

    fn collectParts(
        ctx: *AnalysisContext,
        state: *const OriginState,
        call: types.Expr,
        parts: []const std_models.Part,
        place: Place,
        out: *std.ArrayList(FieldOrigin),
    ) std.mem.Allocator.Error!void {
        if (parts.len == 0 or parts[0].into.len != 0) try out.append(ctx.allocator, .{ .rel = place.rel, .origin = Origin.unknown() });
        // Several parts can come from one operand, which may be a nested call.
        var evaluated: ?struct { from: std_models.Operand, value: origins.Value } = null;
        defer if (evaluated) |*known| known.value.deinit();
        for (parts) |part| {
            std.debug.assert(part.into.len <= 1);
            const is_allocated = part.into.len == 1 and std.mem.eql(u8, part.into[0], origins.allocated_name);
            const field_rel = if (part.into.len == 1) place.rel.child(try ctx.field_names.intern(part.into[0])) else place.rel;
            // The memory of an allocator cannot stand for the value that holds the allocator.
            if (field_rel == null and is_allocated) continue;
            const rel = field_rel orelse place.rel;
            const is_cut = field_rel == null;

            const operand = part.from.of(call) orelse continue;
            if (part.what == .address) {
                const origin = try originOfAddress(ctx, state, operand, place.depth);
                try out.append(ctx.allocator, .{ .rel = rel, .origin = origin, .weak = is_cut });
                continue;
            }
            if (evaluated) |*known| {
                if (!std.meta.eql(known.from, part.from)) {
                    known.value.deinit();
                    evaluated = null;
                }
            }
            if (evaluated == null) evaluated = .{ .from = part.from, .value = try valueOf(ctx, state, operand.node, .{ .depth = place.depth }) };
            const value = &evaluated.?.value;
            switch (part.what) {
                .address => unreachable,
                .elements => {
                    const path = elementsPath(ctx, operand) orelse continue;
                    try out.append(ctx.allocator, .{ .rel = rel, .origin = state.storedBehind(path, path.fields.len - 1), .weak = is_cut });
                },
                .value => if (is_cut) {
                    try out.append(ctx.allocator, .{ .rel = rel, .origin = value.part(.{}), .weak = true });
                } else {
                    try value.appendPart(.{}, rel, out);
                },
                .memory, .pointer_into_memory => {
                    const memory = memoryOfValue(ctx, state, operand.node, value);
                    // A list with its items on the heap is not on the heap itself.
                    var origin: Origin = switch (memory.kind) {
                        .stack, .static, .unknown => memory,
                        .heap, .outliving => if (part.what == .memory) heapOrigin(ctx, call.node) else .unknown(),
                    };
                    origin.owner = memory.owner;
                    if (part.from == .receiver and parts.len <= 2 and part.what == .memory and !movesOut(parts)) {
                        origin.owner = localOwner(ctx, operand.node) orelse origin.owner;
                    }
                    try out.append(ctx.allocator, .{ .rel = rel, .origin = origin, .weak = is_cut });
                },
            }
        }
    }

    /// True when the call takes the memory away from its receiver.
    fn movesOut(parts: []const std_models.Part) bool {
        for (parts) |part| {
            if (part.what == .elements) return true;
        }
        return false;
    }

    /// The local whose `deinit` frees the memory that `expr_node` reaches or hands out.
    fn localOwner(ctx: *AnalysisContext, expr_node: u32) ?ids.VarId {
        const expr = ctx.file.expr(expr_node);
        if (expr.tag() != .identifier or !ctx.file.isLocalOf(expr_node, ctx.fn_node)) return null;
        if (!std_models.isOwner(expr) or isReplaced(ctx, expr_node)) return null;
        return varOf(ctx, expr_node);
    }

    /// True when the memory of the variable may get another owner: an assignment writes it or a
    /// part of it, its address goes somewhere, or a method moves the memory out.
    fn isReplaced(ctx: *AnalysisContext, ident_node: u32) bool {
        const changes = ctx.file.changesOf(ident_node) orelse return true;
        if (changes.replaced or changes.partly_written or changes.address_taken) return true;
        const uses = usesOf(ctx, ident_node) orelse return false;
        return uses.moves_out;
    }

    /// What the file does with a local that has a storing method, as standard containers have.
    const ContainerUses = struct {
        /// Calls that store an element.
        stores: u32 = 0,
        reads_element: bool = false,
        /// Each use of the name leaves the stored elements as they are and gives no other name to
        /// them.
        keeps_elements: bool = true,
        /// A method may give the memory to somebody else.
        moves_out: bool = false,
    };

    fn collectContainerUses(allocator: std.mem.Allocator, file: *const types.File, all_uses: *std.AutoHashMap(ids.VarId, ContainerUses)) !void {
        const tree = file.tree;
        for (tree.nodes.items(.tag), 0..) |tag, i| {
            if (!call_utils.isCallNode(tag)) continue;
            var buffer: [1]std.zig.Ast.Node.Index = undefined;
            const call = tree.fullCall(&buffer, @enumFromInt(i)) orelse continue;
            if (tree.nodeTag(call.ast.fn_expr) != .field_access) continue;
            const base, const name_token = tree.nodeData(call.ast.fn_expr).node_and_token;
            const decl = file.declOf(storageRoot(tree, @intFromEnum(base)) orelse continue) orelse continue;
            if (decl.kind != .local_var) continue;
            const uses = (try all_uses.getOrPutValue(ids.varId(decl.name_token), .{})).value_ptr;
            const name = tree.tokenSlice(name_token);
            if (isStoringMethod(name)) uses.stores += 1;
            for ([_][]const u8{ "move", "swap", "toManaged", "toArrayList", "toOwnedSlice" }) |prefix| {
                if (std.mem.startsWith(u8, name, prefix)) uses.moves_out = true;
            }
        }
        if (all_uses.count() == 0) return;

        const parent_map = try ast_walk.buildParentMap(allocator, tree);
        defer allocator.free(parent_map);
        for (tree.nodes.items(.tag), 0..) |tag, i| {
            if (tag != .identifier) continue;
            const decl = file.declOf(@intCast(i)) orelse continue;
            const uses = all_uses.getPtr(ids.varId(decl.name_token)) orelse continue;
            switch (containerUse(tree, parent_map, @intCast(i))) {
                .harmless => {},
                .reads_element => uses.reads_element = true,
                .unknown => uses.keeps_elements = false,
            }
        }
    }

    fn isStoringMethod(name: []const u8) bool {
        for (sequence_store_methods ++ map_store_methods) |method| {
            if (std.mem.eql(u8, name, method)) return true;
        }
        return false;
    }

    /// What the use `ident_node` of a container does with its elements. Only uses that are known
    /// to be harmless count as such: a method that stores, `deinit`, a look at the size, a loop
    /// over the items by value, and a `return` of the container, its items or one of them.
    fn containerUse(tree: *const std.zig.Ast, parent_map: []const u32, ident_node: u32) enum { harmless, reads_element, unknown } {
        const tags = tree.nodes.items(.tag);
        const access = parent_map[ident_node];
        if (isReturned(tree, parent_map, ident_node)) return .harmless;
        if (tags[access] != .field_access) return .unknown;
        const name = tree.tokenSlice(tree.nodeData(@enumFromInt(access)).node_and_token[1]);
        const outer = parent_map[access];

        if (call_utils.isCallNode(tags[outer])) {
            var buffer: [1]std.zig.Ast.Node.Index = undefined;
            const call = tree.fullCall(&buffer, @enumFromInt(outer)) orelse return .unknown;
            if (@intFromEnum(call.ast.fn_expr) == access) {
                if (isStoringMethod(name)) return .harmless;
                for ([_][]const u8{ "deinit", "count", "ensureTotalCapacity", "ensureTotalCapacityPrecise", "ensureUnusedCapacity" }) |method| {
                    if (std.mem.eql(u8, name, method)) return .harmless;
                }
                return if (std.mem.startsWith(u8, name, "toOwnedSlice") and isReturned(tree, parent_map, outer)) .harmless else .unknown;
            }
        }
        if (std.mem.eql(u8, name, "capacity")) return .harmless;
        if (!std.mem.eql(u8, name, "items")) return .unknown;
        if (isReturned(tree, parent_map, access)) return .harmless;
        switch (tags[outer]) {
            .field_access => return if (std.mem.eql(u8, tree.tokenSlice(tree.nodeData(@enumFromInt(outer)).node_and_token[1]), "len")) .harmless else .unknown,
            .@"for", .for_simple => {
                const loop = tree.fullFor(@enumFromInt(outer)) orelse return .unknown;
                var token = loop.payload_token;
                for (loop.ast.inputs) |input| {
                    const by_pointer = tree.tokenTag(token) == .asterisk;
                    if (@intFromEnum(input) == access) return if (by_pointer) .unknown else .harmless;
                    token += if (by_pointer) 3 else 2;
                }
                return .unknown;
            },
            .array_access => {
                if (@intFromEnum(tree.nodeData(@enumFromInt(outer)).node_and_node[0]) != access) return .unknown;
                // `items[0]`, or a named field of it. The parts of a tuple are not told apart.
                var element = outer;
                while (tags[parent_map[element]] == .field_access) {
                    element = parent_map[element];
                    const field = types.identifierName(tree, tree.nodeData(@enumFromInt(element)).node_and_token[1]) orelse return .unknown;
                    if (field.len == 0 or std.ascii.isDigit(field[0])) return .unknown;
                }
                return if (isReturned(tree, parent_map, element)) .reads_element else .unknown;
            },
            else => return .unknown,
        }
    }

    /// True when `node` is what a `return` gives, or a field value of a literal that it gives.
    fn isReturned(tree: *const std.zig.Ast, parent_map: []const u32, node: u32) bool {
        var current = parent_map[node];
        var buffer: [2]std.zig.Ast.Node.Index = undefined;
        while (true) : (current = parent_map[current]) switch (tree.nodeTag(@enumFromInt(current))) {
            .@"return" => return true,
            .grouped_expression, .@"try" => {},
            else => if (tree.fullStructInit(&buffer, @enumFromInt(current)) == null) return false,
        };
    }

    fn usesOf(ctx: *AnalysisContext, node: u32) ?ContainerUses {
        const decl = ctx.file.declOf(storageRoot(ctx.tree, node) orelse return null) orelse return null;
        return ctx.container_uses.get(ids.varId(decl.name_token));
    }

    /// True when what is stored in the container is known to stay in it. When several calls store
    /// something, nothing tells which of it a read of one element gives.
    fn keepsElements(ctx: *AnalysisContext, container_node: u32) bool {
        if (ctx.tree.nodeTag(@enumFromInt(container_node)) != .identifier) return false;
        const uses = usesOf(ctx, container_node) orelse return false;
        return uses.keeps_elements and !(uses.reads_element and uses.stores > 1);
    }

    /// Where the elements of a standard container are tracked, when it has a tracked path.
    fn elementsPath(ctx: *AnalysisContext, container: types.Expr) ?Path {
        const container_type = container.declaredType() orelse return null;
        const model = std_models.containerOf(container_type) orelse return null;
        const base = readPath(ctx, container.node) orelse return null;
        const holder: FieldChain = if (model.has_items) .of(ctx.field_names.lookup("items")) else .{};
        const path = base.concat(holder.child(element_field) orelse return null);
        return if (path.clamped) null else path.path;
    }

    /// The value of `expr_node`, which the caller owns.
    fn valueOf(ctx: *AnalysisContext, state: *const OriginState, expr_node: u32, place: Place) std.mem.Allocator.Error!origins.Value {
        var parts: std.ArrayList(FieldOrigin) = .empty;
        defer parts.deinit(ctx.allocator);
        try collectValue(ctx, state, expr_node, place, &parts);
        var value = origins.Value.init(ctx.allocator);
        errdefer value.deinit();
        try value.join(parts.items);
        return value;
    }

    /// Origin of `&operand`, or of the operand when it is a pointer already.
    fn originOfAddress(ctx: *AnalysisContext, state: *const OriginState, operand: types.Expr, depth: u32) std.mem.Allocator.Error!Origin {
        if (isPointer(ctx, operand)) return originOfExpr(ctx, state, operand.node, depth);
        return originFromAddressOf(ctx, state, operand.node, operand.node, depth);
    }

    /// Origin of the memory that an allocator hands out. An allocator that the function receives,
    /// or finds in storage that outlives it, hands out memory that outlives it too. For any
    /// other one, only what made it tells, never its name.
    fn memoryOf(ctx: *AnalysisContext, state: *const OriginState, expr_node: u32, depth: u32) std.mem.Allocator.Error!Origin {
        var value = try valueOf(ctx, state, expr_node, .{ .depth = depth });
        defer value.deinit();
        return memoryOfValue(ctx, state, expr_node, &value);
    }

    /// The same for the allocator `expr_node`, whose value is known already.
    fn memoryOfValue(ctx: *AnalysisContext, state: *const OriginState, expr_node: u32, value: *const origins.Value) Origin {
        const memory = value.allocated();
        if (memory.kind != .unknown or memory.owner != null) return memory;
        if (originBehindPointer(ctx, state, expr_node, .of(allocated_field))) |behind| {
            if (behind.kind != .unknown) return behind;
        }
        return if (outlivingStorage(ctx, expr_node, max_type_depth) != null) heapOrigin(ctx, expr_node) else Origin.unknown();
    }

    /// True for an expression that is an allocator, by its type or by its name, or by those of
    /// what a variable without a type is initialized with.
    fn isAllocator(ctx: *AnalysisContext, expr_node: u32) bool {
        if (std_models.isAllocator(ctx.file.expr(expr_node))) return true;
        var node = expr_node;
        for (0..max_type_depth) |_| {
            if (allocator_utils.isAllocatorExpr(ctx.tree, ctx.type_ctx, node)) return true;
            if (ctx.tree.nodes.items(.tag)[node] != .identifier) return false;
            const decl = ctx.file.varDeclOf(node) orelse return false;
            if (decl.ast.type_node != .none) return false;
            node = @intFromEnum(decl.ast.init_node.unwrap() orelse return false);
        }
        return false;
    }

    /// Appends what a call returns when the called function is analyzed, keeping the fields of
    /// the result that hold different parameters apart.
    fn collectCallResult(ctx: *AnalysisContext, state: *const OriginState, call: types.Expr, place: Place, out: *std.ArrayList(FieldOrigin)) std.mem.Allocator.Error!void {
        var value = origins.Value.init(ctx.allocator);
        defer value.deinit();
        var parts: std.ArrayList(FieldOrigin) = .empty;
        defer parts.deinit(ctx.allocator);
        const unknown: FieldOrigin = .{ .rel = .{}, .origin = Origin.unknown() };
        try value.join(&.{unknown});

        if (place.depth > 0) {
            if (call.callee()) |callee| {
                for (try ctx.call_results.get(call.node, callee, place.depth - 1)) |returned| {
                    var rel: FieldChain = .{};
                    for (returned.into.slice()) |name| {
                        rel = rel.child(try ctx.field_names.intern(name)) orelse break;
                    }
                    // Several returns may fill one field, so each joins what the others gave.
                    parts.clearRetainingCapacity();
                    if (rel.len > 0) try parts.append(ctx.allocator, unknown);
                    try collectReturnedParam(ctx, state, call, callee, returned, .{ .rel = rel, .depth = place.depth - 1 }, &parts);
                    try value.join(parts.items);
                }
            }
        }
        try value.appendPart(.{}, place.rel, out);
    }

    /// Appends what `call` returns of one parameter of the function `callee`.
    fn collectReturnedParam(
        ctx: *AnalysisContext,
        state: *const OriginState,
        call: types.Expr,
        callee: types.Callee,
        returned: ReturnedParam,
        place: Place,
        out: *std.ArrayList(FieldOrigin),
    ) std.mem.Allocator.Error!void {
        const depth = place.depth;
        const single = blk: {
            const arg = callee.argument(call, returned.index) orelse break :blk Origin.unknown();
            // A method that takes `*Self` gets the address of a receiver that is a value.
            const is_implicit_address = callee.isReceiver(returned.index) and returned.is_indirect and !arg.isIndirect() and
                (arg.tag() != .identifier or declaredIndirection(ctx, arg.node) == .none);
            const names = returned.fields.slice();
            if (names.len == 0) {
                if (is_implicit_address) break :blk try originFromAddressOf(ctx, state, arg.node, arg.node, depth);
                return collectValue(ctx, state, arg.node, place, out);
            }

            // The body tells that `ptr` is the one of a slice only when it knows the type of the parameter.
            if (names.len == 1 and std.mem.eql(u8, names[0], "ptr") and isSequence(arg)) break :blk try originOfExpr(ctx, state, arg.node, depth);

            var fields: FieldChain = .{};
            for (names) |name| fields = fields.child(try ctx.field_names.intern(name)) orelse break;

            // The result is what a field holds. The origin of a pointer tells where the pointee
            // lives, not what its fields hold, so only a pointee that the caller names has an answer.
            // An `anytype` parameter does not tell that it is a pointer, but its argument does.
            const holder = if (is_implicit_address)
                arg
            else if (arg.tag() == .address_of)
                arg.at(arg.data().node)
            else holder: {
                if (originBehindPointer(ctx, state, arg.node, fields)) |origin| break :blk origin;
                if (returned.is_indirect or isPointer(ctx, arg)) break :blk Origin.unknown();
                break :holder arg;
            };
            if (readPath(ctx, holder.node)) |base| {
                if (chainHasUnion(ctx, holder.node)) break :blk state.valueAt(base);
                const part = base.concat(fields);
                if (part.clamped) break :blk state.partAt(base, fields);
                return state.appendValue(part.path, place.rel, out);
            }
            var buffer: [2]std.zig.Ast.Node.Index = undefined;
            if (returned.is_indirect and ctx.tree.fullStructInit(&buffer, @enumFromInt(holder.node)) == null) break :blk Origin.unknown();
            // `.{ .buffer = &buf, .seed = &seed }`: only the field that the function returns counts.
            return collectPart(ctx, state, holder.node, fields, place, out);
        };
        try out.append(ctx.allocator, .{ .rel = place.rel, .origin = single });
    }

    /// Appends the part `fields` of the value of `expr_node`.
    fn collectPart(ctx: *AnalysisContext, state: *const OriginState, expr_node: u32, fields: FieldChain, place: Place, out: *std.ArrayList(FieldOrigin)) std.mem.Allocator.Error!void {
        var value = try valueOf(ctx, state, expr_node, .{ .depth = place.depth });
        defer value.deinit();
        try value.appendPart(fields, place.rel, out);
    }

    /// True when the value is a slice, or a pointer to an array.
    fn isSequence(expr: types.Expr) bool {
        if (views.viewOf(expr)) |view| return view == .sequence;
        const declared = expr.declaredType() orelse return false;
        if (declared.shape() == .slice) return true;
        return declared.shape() == .pointer and declared.pointeeOrSelf().isArrayType();
    }

    /// True when the value is a pointer or a slice, by its type or by what initializes it.
    fn isPointer(ctx: *AnalysisContext, expr: types.Expr) bool {
        if (expr.isIndirect()) return true;
        if (expr.tag() == .identifier and declaredIndirection(ctx, expr.node) != .none) return true;
        return initializerShape(ctx, expr.node) == .indirect;
    }

    /// Origin of the pointers in the elements that `gpa.dupe(T, items)` copies. The copy is new
    /// memory, but `gpa.dupe([]u8, &.{&buf})` still holds a pointer to `buf`.
    fn originOfCopiedElements(ctx: *AnalysisContext, state: *const OriginState, call_node: u32, depth: u32) std.mem.Allocator.Error!Origin {
        const call_info = resolveCallInfo(ctx, call_node) orelse return Origin.unknown();
        if (!allocator_utils.isDupeMethod(call_info.method_name)) return Origin.unknown();
        const element_node = call_utils.callParam(ctx.tree, call_node, 0) orelse return Origin.unknown();
        if (ctx.file.expr(element_node).shape() == .pointer_free) return Origin.unknown();

        const items = ctx.file.expr(call_utils.callParam(ctx.tree, call_node, 1) orelse return Origin.unknown());
        switch (items.tag()) {
            .address_of => return originOfExpr(ctx, state, @intFromEnum(items.data().node), depth),
            .slice, .slice_open, .slice_sentinel => {
                const slice = ctx.tree.fullSlice(@enumFromInt(items.node)) orelse return Origin.unknown();
                const sliced = ctx.file.expr(@intFromEnum(slice.ast.sliced));
                return if (sliced.isArrayValue()) try originOfExpr(ctx, state, sliced.node, depth) else Origin.unknown();
            },
            else => return Origin.unknown(),
        }
    }

    fn originFromCapturedArgs(
        ctx: *AnalysisContext,
        state: *const OriginState,
        call_info: CallInfo,
        param_indices: []const u32,
        depth: u32,
    ) std.mem.Allocator.Error!Origin {
        var combined = Origin.unknown();
        var has_any = false;
        for (param_indices) |param_index| {
            const arg_node = call_utils.callParam(ctx.tree, call_info.call_node, @intCast(param_index)) orelse continue;
            const origin = try originOfExpr(ctx, state, arg_node, depth);
            combined = if (!has_any) origin else mergeOrigin(combined, origin);
            has_any = true;
        }
        return if (has_any) combined else Origin.unknown();
    }

    /// Origin of the pointers a field read yields. Reading an array field copies the array,
    /// so the field's own storage is not part of the result; see `originOfStorage`.
    fn originFromFieldAccess(ctx: *AnalysisContext, state: *const OriginState, expr_node: u32, depth: u32) std.mem.Allocator.Error!Origin {
        if (originOfIndirectRead(ctx, state, expr_node)) |origin| return origin;
        if (readPath(ctx, expr_node)) |path| return state.valueAt(path);
        if (callOfFieldRead(ctx, expr_node) != null) return mergedValue(ctx, state, expr_node, .{ .depth = depth });
        return originOfExpr(ctx, state, @intFromEnum(ctx.tree.nodes.items(.data)[expr_node].node_and_token[0]), depth);
    }

    /// The operand of a field read when it is a call, also with its error handled by `try`.
    fn callOfFieldRead(ctx: *AnalysisContext, expr_node: u32) ?u32 {
        const base: u32 = @intFromEnum(ctx.tree.nodes.items(.data)[expr_node].node_and_token[0]);
        if (unwrapCallNode(ctx.tree, base) == null or ctx.tree.nodes.items(.tag)[base] == .@"catch") return null;
        return base;
    }

    /// The tracked path that a variable or field chain such as `h.inner.ptr` reads from.
    fn readPath(ctx: *AnalysisContext, expr_node: u32) ?Path {
        const tree = ctx.tree;
        const tags = tree.nodes.items(.tag);
        const datas = tree.nodes.items(.data);
        if (expr_node >= tags.len) return null;

        switch (tags[expr_node]) {
            .identifier => return Path.root(varOf(ctx, expr_node) orelse return null),
            .grouped_expression => return readPath(ctx, @intFromEnum(datas[expr_node].node_and_token[0])),
            .deref => return readPath(ctx, @intFromEnum(datas[expr_node].node)),
            .field_access => {
                const base_node = @intFromEnum(datas[expr_node].node_and_token[0]);
                const base = readPath(ctx, base_node) orelse return null;
                // The fields of a union share storage, so a read of one sees what any of them holds.
                if (chainHasUnion(ctx, base_node)) return base;
                const field_name = identifierName(tree, datas[expr_node].node_and_token[1]) orelse return base;
                return childPath(base, ctx.field_names.lookup(field_name));
            },
            .array_access => {
                const base = readPath(ctx, @intFromEnum(datas[expr_node].node_and_node[0])) orelse return null;
                return childPath(base, element_field);
            },
            else => return null,
        }
    }

    /// `base` extended by `name`. Past `max_path_depth`, the prefix stands for everything below it.
    fn childPath(base: Path, name: u32) Path {
        return .{ .var_id = base.var_id, .fields = base.fields.child(name) orelse base.fields };
    }

    /// True when `expr_node` is a union, or lies inside one, as declared types tell.
    fn chainHasUnion(ctx: *AnalysisContext, expr_node: u32) bool {
        const tags = ctx.tree.nodes.items(.tag);
        const datas = ctx.tree.nodes.items(.data);
        var node = expr_node;
        while (node < tags.len) {
            if (isUnionValue(ctx, node)) return true;
            switch (tags[node]) {
                .field_access, .grouped_expression, .unwrap_optional => node = @intFromEnum(datas[node].node_and_token[0]),
                .array_access => node = @intFromEnum(datas[node].node_and_node[0]),
                .deref => node = @intFromEnum(datas[node].node),
                else => return false,
            }
        }
        return false;
    }

    fn isUnionValue(ctx: *AnalysisContext, expr_node: u32) bool {
        const type_node = ctx.file.expr(expr_node).declaredType() orelse return false;
        const container = type_node.pointeeOrSelf().container() orelse return false;
        return container.isUnion();
    }

    const AssignTarget = struct {
        path: Path,
        /// The assignment replaces what `path` held; otherwise it may write only part of it,
        /// or the location may also be reached through an alias, and the old origin survives.
        strong: bool,
    };

    /// The path an assignment writes. Writes to a variable or to a field chain of a local struct
    /// replace the old origin. A write through an array element joins into the element paths of
    /// the array (`hs[i].ptr` into `hs[].ptr`), since all elements share them; a write to a union
    /// field joins into the union, whose fields share storage; a write through a pointer, or to a
    /// struct whose address is taken, joins too, since an alias may still observe the old origin.
    fn assignTarget(ctx: *AnalysisContext, lhs_node: u32) !?AssignTarget {
        const tree = ctx.tree;
        const tags = tree.nodes.items(.tag);
        const datas = tree.nodes.items(.data);
        if (lhs_node >= tags.len) return null;

        switch (tags[lhs_node]) {
            .identifier => {
                const var_id = varOf(ctx, lhs_node) orelse return null;
                return .{ .path = Path.root(var_id), .strong = true };
            },
            .grouped_expression => return assignTarget(ctx, @intFromEnum(datas[lhs_node].node_and_token[0])),
            .deref => {
                const base = try assignTarget(ctx, @intFromEnum(datas[lhs_node].node)) orelse return null;
                return .{ .path = base.path, .strong = false };
            },
            .field_access => {
                const base_node = @intFromEnum(datas[lhs_node].node_and_token[0]);
                const base = try assignTarget(ctx, base_node) orelse return null;
                if (chainHasUnion(ctx, base_node)) return .{ .path = base.path, .strong = false };
                const field_name = identifierName(tree, datas[lhs_node].node_and_token[1]) orelse
                    return .{ .path = base.path, .strong = false };
                const name = try ctx.field_names.intern(field_name);
                const fields = base.path.fields.child(name) orelse return .{ .path = base.path, .strong = false };
                return .{
                    .path = .{ .var_id = base.path.var_id, .fields = fields },
                    .strong = base.strong and isByValueStorage(ctx, base_node),
                };
            },
            .array_access => {
                const base = try assignTarget(ctx, @intFromEnum(datas[lhs_node].node_and_node[0])) orelse return null;
                return .{ .path = childPath(base.path, element_field), .strong = false };
            },
            else => return null,
        }
    }

    /// True when `expr_node` names a struct held by value in a local variable whose address is
    /// never taken, so that writing one of its fields cannot be observed through an alias. Each
    /// step must resolve to a container type: a pointer, or a type that does not resolve, may
    /// reach storage that an alias shares.
    fn isByValueStorage(ctx: *AnalysisContext, expr_node: u32) bool {
        const tree = ctx.tree;
        const tags = tree.nodes.items(.tag);
        const datas = tree.nodes.items(.data);
        if (expr_node >= tags.len) return false;

        switch (tags[expr_node]) {
            .identifier => {
                const var_id = varOf(ctx, expr_node) orelse return false;
                if (ctx.address_taken.contains(var_id)) return false;
                if (!ctx.file.isLocalOf(expr_node, ctx.fn_node)) return false;
                if (ctx.file.expr(expr_node).declaredType()) |type_node| {
                    return type_node.container() != null;
                }
                const full = ctx.file.varDeclOf(expr_node) orelse return false;
                const init_node = full.ast.init_node.unwrap() orelse return false;
                var buf: [2]std.zig.Ast.Node.Index = undefined;
                return tree.fullStructInit(&buf, init_node) != null;
            },
            .grouped_expression => return isByValueStorage(ctx, @intFromEnum(datas[expr_node].node_and_token[0])),
            .field_access => {
                const type_node = ctx.file.expr(expr_node).declaredType() orelse return false;
                if (type_node.container() == null) return false;
                return isByValueStorage(ctx, @intFromEnum(datas[expr_node].node_and_token[0]));
            },
            else => return false,
        }
    }

    /// Where the value of an expression goes.
    const Place = struct {
        /// The part of the collected value that the expression gives.
        rel: FieldChain = .{},
        /// The type that the place asks for, if that is known; a literal without a type takes it.
        result_type: ?types.Expr = null,
        /// Bounds the called functions that are followed.
        depth: u32,
        /// The value goes to a variable of its own. What its pointer leads to is then found
        /// through the initializer, which tells more than a copy made now.
        is_variable: bool = false,

        fn field(self: Place, rel: FieldChain, field_type: ?types.Expr) Place {
            return .{ .rel = rel, .result_type = field_type, .depth = self.depth };
        }
    };

    /// Appends the origins of the value of `expr_node`, keeping the struct fields of initializers,
    /// of tracked paths and of call results apart.
    fn collectValue(
        ctx: *AnalysisContext,
        state: *const OriginState,
        expr_node: u32,
        place: Place,
        out: *std.ArrayList(FieldOrigin),
    ) std.mem.Allocator.Error!void {
        const allocator = ctx.allocator;
        const tree = ctx.tree;
        const tags = tree.nodes.items(.tag);
        const datas = tree.nodes.items(.data);
        const rel = place.rel;
        if (place.result_type) |type_expr| {
            // `const n: u32 = read(&local);`: whatever the call returns, `n` is a scalar.
            if (type_expr.shape() == .pointer_free) return out.append(allocator, .{ .rel = rel, .origin = Origin.unknown() });
        }
        if (expr_node >= tags.len) return out.append(allocator, .{ .rel = rel, .origin = Origin.unknown() });

        switch (tags[expr_node]) {
            .grouped_expression, .unwrap_optional => return collectValue(ctx, state, @intFromEnum(datas[expr_node].node_and_token[0]), place, out),
            .@"try" => return collectValue(ctx, state, @intFromEnum(datas[expr_node].node), place, out),
            .struct_init,
            .struct_init_comma,
            .struct_init_one,
            .struct_init_one_comma,
            .struct_init_dot,
            .struct_init_dot_comma,
            .struct_init_dot_two,
            .struct_init_dot_two_comma,
            => {
                // Fields the initializer leaves out take their comptime defaults.
                try out.append(allocator, .{ .rel = rel, .origin = Origin.unknown() });
                var buf: [2]std.zig.Ast.Node.Index = undefined;
                const struct_init = tree.fullStructInit(&buf, @enumFromInt(expr_node)) orelse return;
                const literal_type = ctx.file.expr(expr_node).valueType() orelse place.result_type;
                for (struct_init.ast.fields) |value_node| {
                    const value_idx = @intFromEnum(value_node);
                    const field_type = initializedFieldType(ctx, literal_type, value_idx);
                    const name_token = types.structInitFieldNameToken(tree, value_idx);
                    const field_name = if (name_token) |token| identifierName(tree, token) else null;
                    const field_rel = if (field_name) |name| rel.child(try ctx.field_names.intern(name)) else null;
                    if (field_rel) |inner| {
                        try collectValue(ctx, state, value_idx, place.field(inner, field_type), out);
                    } else {
                        const origin = try mergedValue(ctx, state, value_idx, place.field(.{}, field_type));
                        try out.append(allocator, .{ .rel = rel, .origin = origin, .weak = true });
                    }
                }
            },
            .identifier, .field_access => {
                const first = out.items.len;
                const source = readPath(ctx, expr_node);
                if (source == null and tags[expr_node] == .field_access and callOfFieldRead(ctx, expr_node) != null and !isPointerFree(ctx, expr_node)) {
                    const base_node, const name_token = datas[expr_node].node_and_token;
                    const name = identifierName(tree, name_token);
                    const field: FieldChain = if (name) |known| .of(try ctx.field_names.intern(known)) else .{};
                    return collectPart(ctx, state, @intFromEnum(base_node), field, place, out);
                }
                const is_opaque = ctx.file.expr(expr_node).isPointerFreeRead() or originOfIndirectRead(ctx, state, expr_node) != null;
                const tracked = if (source) |path| (if (!is_opaque and state.tracksVar(path.var_id)) path else null) else null;
                if (tracked) |path| {
                    try state.appendValue(path, rel, out);
                } else {
                    try appendOrigin(ctx, state, expr_node, place, out);
                }
                const owner_node = if (tags[expr_node] == .identifier) expr_node else listOfItems(ctx, expr_node);
                if (owner_node) |node| {
                    if (!isPointerFree(ctx, expr_node)) out.items[first].origin.owner = localOwner(ctx, node) orelse out.items[first].origin.owner;
                }
                for (out.items[first..]) |part| {
                    if (part.rel.len == rel.len + 1 and part.rel.isAllocated()) return;
                }
                if (!isAllocator(ctx, expr_node) or outlivingStorage(ctx, expr_node, max_type_depth) == null) return;
                const memory_rel = rel.child(allocated_field) orelse return;
                try out.append(allocator, .{ .rel = memory_rel, .origin = heapOrigin(ctx, expr_node) });
            },
            .address_of => {
                try appendOrigin(ctx, state, expr_node, place, out);
                if (!place.is_variable) try collectPointee(ctx, state, @intFromEnum(datas[expr_node].node), place, out);
            },
            .slice, .slice_open, .slice_sentinel => {
                try appendOrigin(ctx, state, expr_node, place, out);
                const slice = tree.fullSlice(@enumFromInt(expr_node)) orelse return;
                try collectPointee(ctx, state, @intFromEnum(slice.ast.sliced), place, out);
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
                try out.append(allocator, .{ .rel = rel, .origin = Origin.unknown() });
                var buf: [2]std.zig.Ast.Node.Index = undefined;
                const array_init = tree.fullArrayInit(&buf, @enumFromInt(expr_node)) orelse return;
                const literal_type = ctx.file.expr(expr_node).valueType() orelse place.result_type;
                const element_type = if (literal_type) |array_type| array_type.payloadType().elementType() else null;
                for (array_init.ast.elements) |element| {
                    const origin = try mergedValue(ctx, state, @intFromEnum(element), place.field(.{}, element_type));
                    try out.append(allocator, .{ .rel = rel, .origin = origin, .weak = true });
                }
            },
            .array_access => {
                if (!isPointerFree(ctx, expr_node)) {
                    if (storedElement(ctx, expr_node)) |element| return state.appendStored(element.path, element.outer_len, rel, out);
                }
                return appendOrigin(ctx, state, expr_node, place, out);
            },
            .call, .call_comma, .call_one, .call_one_comma => return collectCall(ctx, state, expr_node, place, out),
            .@"catch", .@"orelse" => {
                const value, const other = datas[expr_node].node_and_node;
                return collectAlternatives(ctx, state, &.{ value, other }, place, out);
            },
            .@"if", .if_simple => {
                const full = tree.fullIf(@enumFromInt(expr_node)) orelse return appendOrigin(ctx, state, expr_node, place, out);
                const else_expr = full.ast.else_expr.unwrap() orelse return collectValue(ctx, state, @intFromEnum(full.ast.then_expr), place, out);
                return collectAlternatives(ctx, state, &.{ full.ast.then_expr, else_expr }, place, out);
            },
            .@"switch", .switch_comma => {
                var results: std.ArrayList(std.zig.Ast.Node.Index) = .empty;
                defer results.deinit(allocator);
                for (tree.switchFull(@enumFromInt(expr_node)).ast.cases) |case_node| {
                    const case = tree.fullSwitchCase(case_node) orelse continue;
                    try results.append(allocator, case.ast.target_expr);
                }
                return collectAlternatives(ctx, state, results.items, place, out);
            },
            else => return appendOrigin(ctx, state, expr_node, place, out),
        }
    }

    /// The `list` of `list.items`, for a standard list.
    fn listOfItems(ctx: *AnalysisContext, expr_node: u32) ?u32 {
        const expr = ctx.file.expr(expr_node);
        if (std_models.itemsElementType(expr, max_type_depth) == null) return null;
        return @intFromEnum(expr.data().node_and_token[0]);
    }

    /// Appends what the storage `storage_node` holds when a pointer or slice to it is made: the
    /// elements of an array or slice, or the fields of a struct.
    fn collectPointee(ctx: *AnalysisContext, state: *const OriginState, storage_node: u32, place: Place, out: *std.ArrayList(FieldOrigin)) std.mem.Allocator.Error!void {
        if (isPointerFree(ctx, storage_node)) return;
        if (ctx.file.expr(storage_node).isArrayValue()) {
            const element_rel = place.rel.child(element_field) orelse return;
            const held = try originOfExpr(ctx, state, storage_node, place.depth);
            if (held.kind != .unknown) try out.append(ctx.allocator, .{ .rel = element_rel, .origin = held });
            return;
        }
        var value = try valueOf(ctx, state, storage_node, .{ .depth = place.depth });
        defer value.deinit();
        try value.appendFields(place.rel, out);
    }

    /// Appends the join of the values of which the expression gives one.
    fn collectAlternatives(
        ctx: *AnalysisContext,
        state: *const OriginState,
        nodes: []const std.zig.Ast.Node.Index,
        place: Place,
        out: *std.ArrayList(FieldOrigin),
    ) std.mem.Allocator.Error!void {
        var value = origins.Value.init(ctx.allocator);
        defer value.deinit();
        var parts: std.ArrayList(FieldOrigin) = .empty;
        defer parts.deinit(ctx.allocator);
        for (nodes) |node| {
            if (control_flow.neverYieldsValue(ctx.tree, @intFromEnum(node))) continue;
            parts.clearRetainingCapacity();
            try collectValue(ctx, state, @intFromEnum(node), place.field(.{}, place.result_type), &parts);
            // `if (is_scratch) arena.allocator() else gpa`: which of the two frees the memory
            // depends on the condition, and so may what happens to the memory.
            if (isAllocator(ctx, @intFromEnum(node))) for (parts.items) |*part| {
                part.origin.owner = null;
            };
            try value.join(parts.items);
        }
        try value.appendPart(.{}, place.rel, out);
    }

    fn appendOrigin(ctx: *AnalysisContext, state: *const OriginState, expr_node: u32, place: Place, out: *std.ArrayList(FieldOrigin)) std.mem.Allocator.Error!void {
        try out.append(ctx.allocator, .{ .rel = place.rel, .origin = try originOfExpr(ctx, state, expr_node, place.depth) });
    }

    /// Records the locals whose storage a pointer may reach: those whose address, or the
    /// address of a part, is taken, those a part of which is sliced, and receivers of method
    /// calls, which may take `*Self`.
    fn collectAddressTaken(
        file: *const types.File,
        out: *std.AutoHashMap(ids.VarId, void),
    ) !void {
        const tree = file.tree;
        const tags = tree.nodes.items(.tag);
        const datas = tree.nodes.items(.data);
        for (tags, 0..) |tag, i| {
            const operand: u32 = switch (tag) {
                .address_of => @intFromEnum(datas[i].node),
                .slice, .slice_open, .slice_sentinel => blk: {
                    const slice = tree.fullSlice(@enumFromInt(i)) orelse continue;
                    break :blk @intFromEnum(slice.ast.sliced);
                },
                .call, .call_comma, .call_one, .call_one_comma => blk: {
                    var call_buf: [1]std.zig.Ast.Node.Index = undefined;
                    const full_call = tree.fullCall(&call_buf, @enumFromInt(i)) orelse continue;
                    const callee: u32 = @intFromEnum(full_call.ast.fn_expr);
                    if (tags[callee] != .field_access) continue;
                    break :blk @intFromEnum(datas[callee].node_and_token[0]);
                },
                else => continue,
            };
            const root = storageRoot(tree, operand) orelse continue;
            const decl = file.declOf(root) orelse continue;
            try out.put(ids.varId(decl.name_token), {});
        }
    }

    /// The id of the variable that an identifier refers to. A name of a function has none.
    fn varOf(ctx: *AnalysisContext, ident_node: u32) ?ids.VarId {
        const decl = ctx.file.declOf(ident_node) orelse return null;
        if (decl.kind == .container_fn) return null;
        return ids.varId(decl.name_token);
    }

    const max_type_depth: u32 = types.max_depth;

    /// How the local `ident_node` reaches its data. Taking the address of an element of a pointer or
    /// slice yields an address in the pointee; for a slice's own `len` and `ptr` fields, or for a
    /// pointer's pointee fields, `.slice` and `.pointer` tell the two apart.
    fn declaredIndirection(ctx: *AnalysisContext, ident_node: u32) views.Indirection {
        const tree = ctx.tree;
        const tags = tree.nodes.items(.tag);
        const full = ctx.file.varDeclOf(ident_node) orelse return .none;

        if (full.ast.type_node.unwrap()) |type_node| {
            switch (ctx.file.expr(@intFromEnum(type_node)).shape()) {
                .pointer => return .pointer,
                .slice => return .slice,
                .pointer_free, .other => {},
            }
        }
        const init_node = full.ast.init_node.unwrap() orelse return .none;
        switch (tags[@intFromEnum(init_node)]) {
            .address_of => return .pointer,
            .slice, .slice_open, .slice_sentinel => return .slice,
            else => {},
        }
        if (views.viewOf(ctx.file.expr(@intFromEnum(init_node)))) |shape| return switch (shape) {
            .sequence => |sequence| sequence.indirection,
            .reinterpreted_value => .pointer,
            .syntax_node => .none,
        };
        const init_type = ctx.file.expr(@intFromEnum(init_node)).declaredType() orelse
            return allocationIndirection(ctx, @intFromEnum(init_node), max_type_depth);
        return switch (init_type.shape()) {
            .pointer => .pointer,
            .slice => .slice,
            .pointer_free, .other => .none,
        };
    }

    /// The path of the element that `expr_node` reads, when the elements are tracked apart from
    /// where the slice or list leads, whose path has `outer_len` fields.
    fn storedElement(ctx: *AnalysisContext, expr_node: u32) ?struct { path: Path, outer_len: u8 } {
        const path = readPath(ctx, expr_node) orelse return null;
        if (innerPointerLength(ctx, expr_node)) |len| return .{ .path = path, .outer_len = len };
        const sliced = ctx.tree.nodeData(@enumFromInt(expr_node)).node_and_node[0];
        return if (isSliceOfElements(ctx, @intFromEnum(sliced))) .{ .path = path, .outer_len = 0 } else null;
    }

    /// True for a local slice whose elements are tracked apart from where the slice leads: new
    /// memory of an allocator, the items of a list, or a part of one of these.
    fn isSliceOfElements(ctx: *AnalysisContext, ident_node: u32) bool {
        const tree = ctx.tree;
        var node = ident_node;
        for (0..max_type_depth) |_| {
            switch (tree.nodeTag(@enumFromInt(node))) {
                .identifier => {
                    const full = ctx.file.varDeclOf(node) orelse return false;
                    node = @intFromEnum(full.ast.init_node.unwrap() orelse return false);
                },
                .slice, .slice_open, .slice_sentinel => {
                    const slice = tree.fullSlice(@enumFromInt(node)) orelse return false;
                    node = @intFromEnum(slice.ast.sliced);
                },
                .field_access => return std_models.itemsElementType(ctx.file.expr(node), max_type_depth) != null,
                else => return allocationIndirection(ctx, node, max_type_depth) == .slice,
            }
        }
        return false;
    }

    /// What `expr_node` yields when it is new memory of an allocator, with its error handled by
    /// `try` or by a `catch` that yields no value, also as one of several alternatives: `create`
    /// gives a pointer, the other functions a slice.
    fn allocationIndirection(ctx: *AnalysisContext, expr_node: u32, depth: u32) views.Indirection {
        const tree = ctx.tree;
        const tags = tree.nodes.items(.tag);
        const datas = tree.nodes.items(.data);
        if (depth == 0) return .none;
        switch (tags[expr_node]) {
            .@"try" => return allocationIndirection(ctx, @intFromEnum(datas[expr_node].node), depth - 1),
            .grouped_expression => return allocationIndirection(ctx, @intFromEnum(datas[expr_node].node_and_token[0]), depth - 1),
            .@"catch" => {
                const value, const handler = datas[expr_node].node_and_node;
                if (!control_flow.neverYieldsValue(tree, @intFromEnum(handler))) return .none;
                return allocationIndirection(ctx, @intFromEnum(value), depth - 1);
            },
            // The alternatives have one type, so the first one that tells is enough.
            .@"if", .if_simple => {
                const full = tree.fullIf(@enumFromInt(expr_node)) orelse return .none;
                const first = allocationIndirection(ctx, @intFromEnum(full.ast.then_expr), depth - 1);
                if (first != .none) return first;
                return allocationIndirection(ctx, @intFromEnum(full.ast.else_expr.unwrap() orelse return .none), depth - 1);
            },
            .@"switch", .switch_comma => {
                for (tree.switchFull(@enumFromInt(expr_node)).ast.cases) |case_node| {
                    const case = tree.fullSwitchCase(case_node) orelse continue;
                    const found = allocationIndirection(ctx, @intFromEnum(case.ast.target_expr), depth - 1);
                    if (found != .none) return found;
                }
                return .none;
            },
            .call, .call_comma, .call_one, .call_one_comma => {},
            else => return .none,
        }
        const call_info = resolveCallInfo(ctx, expr_node);
        const is_allocation = if (std_models.resultParts(ctx.file.expr(expr_node), null)) |parts|
            parts.len == 1 and parts[0].what == .memory and parts[0].into.len == 0
        else if (call_info) |info|
            allocator_utils.isAllocatingMethod(info.method_name) and isAllocator(ctx, info.base_node orelse return .none)
        else
            false;
        if (!is_allocation) return .none;
        const name = std_models.calledName(ctx.file.expr(expr_node)) orelse return .none;
        return if (std.mem.eql(u8, name, "create") or std.mem.eql(u8, name, "alignedCreate")) .pointer else .slice;
    }

    /// True when `expr_node` is storage in this stack frame, so that the address of one of its
    /// fields or elements points into the frame. A local, or a chain of by-value fields and array
    /// elements under one, qualifies; reaching through a pointer, a slice's elements, or a
    /// heap-backed local does not. A local that nothing tells the type of may be a pointer, so its
    /// fields and elements are not taken for storage of the frame.
    fn isFrameStorage(ctx: *AnalysisContext, state: *const OriginState, expr_node: u32, access: views.Access) bool {
        const tree = ctx.tree;
        const tags = tree.nodes.items(.tag);
        const datas = tree.nodes.items(.data);
        if (expr_node >= tags.len) return false;

        switch (tags[expr_node]) {
            .identifier => {
                if (!isFrameLocal(ctx, expr_node) or isHeapBacked(ctx, state, expr_node)) return false;
                return switch (declaredIndirection(ctx, expr_node)) {
                    .none => switch (ctx.file.expr(expr_node).holding()) {
                        .value => true,
                        .slice => access == .field,
                        .pointer, .unknown => false,
                    },
                    // `ptr` and `len` are fields of the slice itself.
                    .slice => access == .field,
                    .pointer => false,
                };
            },
            .grouped_expression => return isFrameStorage(ctx, state, @intFromEnum(datas[expr_node].node_and_token[0]), access),
            .field_access => {
                if (!fieldHoldsStorage(ctx, expr_node, access)) return false;
                return isFrameStorage(ctx, state, @intFromEnum(datas[expr_node].node_and_token[0]), .field);
            },
            .array_access => {
                const element_type = ctx.file.expr(expr_node).declaredType() orelse return false;
                const holds_storage = switch (access) {
                    .field => element_type.container() != null,
                    .element => element_type.isArrayType(),
                };
                return holds_storage and isFrameStorage(ctx, state, @intFromEnum(datas[expr_node].node_and_node[0]), .element);
            },
            else => return false,
        }
    }

    /// True when the field `expr_node` holds its own fields (`.field`) or elements (`.element`)
    /// by value rather than through a pointer. The field's declared type decides; when it does
    /// not resolve, the value the field is initialized with tells.
    fn fieldHoldsStorage(ctx: *AnalysisContext, expr_node: u32, access: views.Access) bool {
        const initialized = initializerShape(ctx, expr_node);
        const type_node = ctx.file.expr(expr_node).declaredType() orelse return switch (access) {
            .field => initialized == .struct_value,
            .element => initialized == .array_value,
        };
        return switch (access) {
            .field => switch (type_node.shape()) {
                .pointer => false,
                .slice, .pointer_free => true,
                .other => type_node.container() != null or initialized != .indirect,
            },
            .element => type_node.isArrayType() or initialized == .array_value,
        };
    }

    const InitializerShape = enum { struct_value, array_value, indirect, unknown };

    /// What the declaration of the variable that `expr_node` belongs to initializes the field
    /// chain `expr_node` with: a struct or array literal, a pointer or slice, or something else.
    fn initializerShape(ctx: *AnalysisContext, expr_node: u32) InitializerShape {
        const tree = ctx.tree;
        const value = fieldInitializer(ctx, expr_node) orelse return .unknown;
        var buf: [2]std.zig.Ast.Node.Index = undefined;
        if (tree.fullStructInit(&buf, @enumFromInt(value)) != null) return .struct_value;
        if (tree.fullArrayInit(&buf, @enumFromInt(value)) != null) return .array_value;
        switch (tree.nodes.items(.tag)[value]) {
            .address_of => return .indirect,
            .identifier => {
                const type_node = ctx.file.expr(value).declaredType() orelse return .unknown;
                return switch (type_node.shape()) {
                    .pointer, .slice => .indirect,
                    .pointer_free, .other => .unknown,
                };
            },
            else => return .unknown,
        }
    }

    /// The expression that the declaration of `expr_node`'s variable initializes it with, found
    /// through nested struct literals for a field chain.
    fn fieldInitializer(ctx: *AnalysisContext, expr_node: u32) ?u32 {
        const tree = ctx.tree;
        const tags = tree.nodes.items(.tag);
        const datas = tree.nodes.items(.data);
        if (expr_node >= tags.len) return null;

        switch (tags[expr_node]) {
            .identifier => {
                const full = ctx.file.varDeclOf(expr_node) orelse return null;
                return @intFromEnum(full.ast.init_node.unwrap() orelse return null);
            },
            .grouped_expression => return fieldInitializer(ctx, @intFromEnum(datas[expr_node].node_and_token[0])),
            .field_access => {
                const base_value = fieldInitializer(ctx, @intFromEnum(datas[expr_node].node_and_token[0])) orelse return null;
                const field_name = identifierName(tree, datas[expr_node].node_and_token[1]) orelse return null;
                return structInitField(tree, base_value, field_name);
            },
            else => return null,
        }
    }

    /// The value that the struct literal `init_node` gives to the field `field_name`.
    fn structInitField(tree: *const std.zig.Ast, init_node: u32, field_name: []const u8) ?u32 {
        var buf: [2]std.zig.Ast.Node.Index = undefined;
        const struct_init = tree.fullStructInit(&buf, @enumFromInt(init_node)) orelse return null;
        for (struct_init.ast.fields) |value_node| {
            const value_idx = @intFromEnum(value_node);
            const name_token = types.structInitFieldNameToken(tree, value_idx) orelse continue;
            const name = identifierName(tree, name_token) orelse continue;
            if (std.mem.eql(u8, name, field_name)) return value_idx;
        }
        return null;
    }

    /// True for a local of the function whose storage is in the stack frame.
    fn isFrameLocal(ctx: *AnalysisContext, ident_node: u32) bool {
        return ctx.file.isLocalOf(ident_node, ctx.fn_node) and !ctx.known.isComptimeLocal(ident_node);
    }

    fn isHeapBacked(ctx: *AnalysisContext, state: *const OriginState, ident_node: u32) bool {
        const var_id = varOf(ctx, ident_node) orelse return false;
        return switch (state.effective(Path.root(var_id)).kind) {
            .heap, .outliving => true,
            .unknown, .static, .stack => false,
        };
    }

    /// Origin of a pointer or slice formed by borrowing from `expr_node`'s storage, as slicing does.
    /// An array held directly in a local lives in the stack frame, whereas a pointer or slice
    /// operand lends the memory it points to.
    fn originOfStorage(ctx: *AnalysisContext, state: *const OriginState, expr_node: u32, depth: u32) std.mem.Allocator.Error!Origin {
        const tree = ctx.tree;
        const tags = tree.nodes.items(.tag);
        const datas = tree.nodes.items(.data);
        if (expr_node >= tags.len) return Origin.unknown();

        if (ctx.known.isConstLocalProjection(expr_node, false)) {
            return .{ .kind = .static, .token = treeMainToken(tree, expr_node) };
        }

        switch (tags[expr_node]) {
            .identifier => {
                if (localArrayOriginToken(ctx, expr_node)) |origin_token| {
                    return .{ .kind = .stack, .token = origin_token };
                }
            },
            .field_access => {
                if (localArrayFieldOrigin(ctx, state, expr_node)) |origin| return origin;
                // The array lies where the pointer leads that it is reached through.
                if (ctx.file.expr(expr_node).isArrayValue()) return originFromAddressOf(ctx, state, expr_node, expr_node, depth);
            },
            .array_access => {
                // A slice in an array or list leads to memory of its own.
                if (isSequence(ctx.file.expr(expr_node))) return originOfExpr(ctx, state, expr_node, depth);
                return originOfStorage(ctx, state, @intFromEnum(datas[expr_node].node_and_node[0]), depth);
            },
            .grouped_expression => {
                return originOfStorage(ctx, state, @intFromEnum(datas[expr_node].node_and_token[0]), depth);
            },
            else => {},
        }
        return originOfExpr(ctx, state, expr_node, depth);
    }

    /// Origin of the array that a field of a local holds by value, known from the value that the
    /// declaration of the local initializes the field with, or from the type of the field.
    fn localArrayFieldOrigin(ctx: *AnalysisContext, state: *const OriginState, expr_node: u32) ?Origin {
        const tree = ctx.tree;
        const base_node = @intFromEnum(tree.nodes.items(.data)[expr_node].node_and_token[0]);
        if (!isFrameStorage(ctx, state, base_node, .field)) return null;
        if (fieldInitializer(ctx, expr_node)) |value_node| {
            if (localArrayOriginToken(ctx, value_node)) |token| return .{ .kind = .stack, .token = token };
            if (ctx.file.expr(value_node).isArrayValue()) return .{ .kind = .stack, .token = treeMainToken(tree, value_node) };
        }
        if (!ctx.file.expr(expr_node).isArrayValue()) return null;
        return .{ .kind = .stack, .token = treeMainToken(tree, expr_node) };
    }

    /// The declared name of the local that `ident_node` refers to, when it holds an array by value.
    fn localArrayOriginToken(ctx: *AnalysisContext, ident_node: u32) ?u32 {
        if (!isFrameLocal(ctx, ident_node)) return null;
        if (!ctx.file.expr(ident_node).isArrayValue()) return null;
        const decl = ctx.file.declOf(ident_node) orelse return null;
        return decl.name_token;
    }

    // ---------------------------------------------------------------------------------------
    // Store sinks: a stack-backed value written to storage that outlives the analyzed function.
    // ---------------------------------------------------------------------------------------

    /// Storage that still exists after the analyzed function returns.
    const OutlivingStorage = enum {
        /// Memory that the caller reaches too: the pointee of a parameter.
        pointer,
        /// A container-level variable.
        global,
    };

    fn storageDescription(storage: OutlivingStorage) []const u8 {
        return switch (storage) {
            .pointer => "store through a pointer",
            .global => captureDescription(.global),
        };
    }

    /// The CFG node of a store, with what is needed to follow the paths from it to the exit.
    const StoreSite = struct {
        cfg: *const Cfg,
        succs: []std.ArrayList(EdgeRef),
        cfg_node: ids.CfgNodeId,
    };

    /// What a store wrote to.
    const StoreTarget = struct {
        kind: enum {
            /// `node` is the left side of an assignment.
            assignment,
            /// `node` is the receiver of a call that keeps its argument.
            receiver,
        },
        node: u32,
        /// The fields below `node` that hold the stored value, when that is a part of what an
        /// assignment wrote: `done` for `record.* = .{ .done = &local };`.
        fields: []const []const u8 = &.{},
    };

    fn checkStoreSinks(
        allocator: std.mem.Allocator,
        ctx: *AnalysisContext,
        site: StoreSite,
        state: *const OriginState,
        diagnostics: *std.ArrayList(Diagnostic),
        reported: *std.AutoHashMap(u64, void),
    ) CheckerError!void {
        const node = site.cfg.getNode(site.cfg_node) orelse return;
        const ast_node = node.ir_node.ast_node orelse return;
        switch (node.ir_node.tag) {
            .assign => try checkAssignEscape(allocator, ctx, site, ast_node, state, diagnostics, reported),
            .call => try checkReceiverEscape(allocator, ctx, site, ast_node, state, diagnostics, reported),
            .try_expr, .catch_expr => {
                const call_node = unwrapCallNode(ctx.tree, ast_node) orelse return;
                try checkReceiverEscape(allocator, ctx, site, call_node, state, diagnostics, reported);
            },
            else => {},
        }
    }

    /// Reports `target = value;` when `value` is stack-backed and `target` outlives the function.
    fn checkAssignEscape(
        allocator: std.mem.Allocator,
        ctx: *AnalysisContext,
        site: StoreSite,
        assign_node: u32,
        state: *const OriginState,
        diagnostics: *std.ArrayList(Diagnostic),
        reported: *std.AutoHashMap(u64, void),
    ) CheckerError!void {
        const tree = ctx.tree;
        if (tree.nodes.items(.tag)[assign_node] != .assign) return;
        const pair = tree.nodes.items(.data)[assign_node].node_and_node;
        const lhs_node: u32 = @intFromEnum(pair[0]);
        const rhs_node: u32 = @intFromEnum(pair[1]);

        var value: std.ArrayList(FieldOrigin) = .empty;
        defer value.deinit(allocator);
        try collectValue(ctx, state, rhs_node, .{ .result_type = ctx.file.expr(lhs_node).declaredType(), .depth = ctx.helper_depth }, &value);

        var storage: ?OutlivingStorage = null;
        for (value.items) |part| {
            // An allocator that hands out memory of the frame points into the frame itself.
            if (part.rel.isAllocated()) continue;
            const ending = endingOf(ctx, part.origin, assign_node, rhs_node) orelse continue;
            if (storage == null) {
                storage = outlivingStorage(ctx, lhs_node, max_type_depth) orelse return;
                if (storage == .global and isInProgramEntry(tree, assign_node)) return;
            }

            var fields_buf: [max_path_depth][]const u8 = undefined;
            const target: StoreTarget = .{
                .kind = .assignment,
                .node = lhs_node,
                .fields = fieldChainNames(ctx, part.rel, &fields_buf),
            };
            if (try isUndoneBeforeExit(allocator, ctx, site, assign_node, target)) continue;

            const report_key = reportKey(assign_node, ending.token(tree));
            if (reported.contains(report_key)) continue;
            try reported.put(report_key, {});
            try emitEscapeAtToken(
                allocator,
                ctx,
                tree.firstToken(@enumFromInt(assign_node)),
                ending,
                storageDescription(storage.?),
                diagnostics,
            );
        }
    }

    /// The names of the fields of `chain`, up to the first one that stands for something else
    /// than a named field. A shorter chain names storage that holds the one meant.
    fn fieldChainNames(ctx: *AnalysisContext, chain: FieldChain, buf: *[max_path_depth][]const u8) []const []const u8 {
        var len: usize = 0;
        for (chain.names[0..chain.len]) |id| {
            var iter = ctx.field_names.ids.iterator();
            buf[len] = while (iter.next()) |entry| {
                if (entry.value_ptr.* == id) break entry.key_ptr.*;
            } else break;
            len += 1;
        }
        return buf[0..len];
    }

    /// Reports `receiver.method(value)` when the method keeps `value` in the receiver, `value` is
    /// stack-backed and the receiver outlives the function. The method is one of an escape model
    /// that captures into the receiver, or of a standard container.
    fn checkReceiverEscape(
        allocator: std.mem.Allocator,
        ctx: *AnalysisContext,
        site: StoreSite,
        call_node: u32,
        state: *const OriginState,
        diagnostics: *std.ArrayList(Diagnostic),
        reported: *std.AutoHashMap(u64, void),
    ) CheckerError!void {
        const call_info = resolveCallInfo(ctx, call_node) orelse return;
        var std_indices: [2]u32 = undefined;
        const param_indices: []const u32 = if (resolveEscapeMatch(ctx, call_info)) |match| blk: {
            if (match.captures_into != .receiver) return;
            break :blk match.param_indices;
        } else stdContainerStoredParams(ctx, call_info, &std_indices) orelse return;

        // A model that matches a call without a receiver expression names no storage to judge.
        if (call_info.base_node) |base_node| {
            const storage = outlivingStorage(ctx, base_node, max_type_depth) orelse return;
            if (storage == .global and isInProgramEntry(ctx.tree, call_node)) return;
        }

        var undone: ?bool = null;
        for (param_indices) |param_index| {
            const param_node = call_utils.callParam(ctx.tree, call_info.call_node, @intCast(param_index)) orelse continue;
            const origin = try mergedValue(ctx, state, param_node, .{ .depth = ctx.helper_depth });
            const ending = endingOf(ctx, origin, call_node, param_node) orelse continue;

            if (undone == null) {
                undone = if (call_info.base_node) |base_node|
                    try isUndoneBeforeExit(allocator, ctx, site, call_node, .{ .kind = .receiver, .node = base_node })
                else
                    false;
            }
            if (undone == true) return;

            const report_key = reportKey(call_node, ending.token(ctx.tree));
            if (reported.contains(report_key)) continue;
            try reported.put(report_key, {});
            try emitStackEscapeDiagnostic(allocator, ctx, call_node, ending, .receiver, diagnostics);
        }
    }

    /// The origin of a field read through a local pointer (`head.status`) or through an element
    /// of a local slice (`items[i].name`), or null when `expr_node` is not such a read. The
    /// read copies what the field holds. The origin of the pointer tells where the pointee
    /// lives, not what its fields hold, so the field does not inherit it. The result is what
    /// was stored into that field through the pointer, joined with what the pointee holds there
    /// when the pointer is a `const` whose initializer names it (`&local`, also in the arms of
    /// an `if`, a `switch`, an `orelse` or a labeled block). A field that nothing was stored
    /// into has no known origin.
    fn originOfIndirectRead(ctx: *AnalysisContext, state: *const OriginState, expr_node: u32) ?Origin {
        const datas = ctx.tree.nodes.items(.data);
        const path = readPath(ctx, expr_node) orelse return null;
        if (path.fields.len == 0) return null;
        if (innerPointerLength(ctx, expr_node)) |len| {
            return state.storedBehind(path, len);
        }

        var root = expr_node;
        while (true) {
            switch (ctx.tree.nodes.items(.tag)[root]) {
                .identifier => return originBehindPointer(ctx, state, root, path.fields),
                .field_access, .grouped_expression => root = @intFromEnum(datas[root].node_and_token[0]),
                .array_access => root = @intFromEnum(datas[root].node_and_node[0]),
                .deref => root = @intFromEnum(datas[root].node),
                else => return null,
            }
        }
    }

    /// The length of the path of the innermost field or element that `expr_node` is read through
    /// and that is itself a pointer or slice, such as `list.items` in `list.items[0].name`. Null
    /// when there is none; the variable at the root is judged by `originBehindPointer`.
    fn innerPointerLength(ctx: *AnalysisContext, expr_node: u32) ?u8 {
        const tags = ctx.tree.nodes.items(.tag);
        const datas = ctx.tree.nodes.items(.data);
        var node = expr_node;
        while (true) {
            const is_element = tags[node] == .array_access;
            node = switch (tags[node]) {
                .array_access => @intFromEnum(datas[node].node_and_node[0]),
                .field_access, .grouped_expression, .unwrap_optional => @intFromEnum(datas[node].node_and_token[0]),
                .deref => @intFromEnum(datas[node].node),
                else => return null,
            };
            switch (tags[node]) {
                .field_access, .array_access => {},
                else => continue,
            }
            const base = ctx.file.expr(node);
            const reaches_memory = if (views.viewOf(base)) |view| switch (view) {
                // `len` and `ptr` are the fields of the slice itself.
                .sequence => |sequence| is_element and sequence.indirection != .none and sequence.element != .reinterpreted,
                .reinterpreted_value, .syntax_node => false,
            } else if (base.declaredType()) |declared| switch (declared.shape()) {
                .pointer => true,
                .slice => is_element,
                .pointer_free, .other => false,
            } else false;
            if (reaches_memory) return (readPath(ctx, node) orelse return null).fields.len;
        }
    }

    /// The same for the field chain `fields` behind the pointer or slice `pointer_node`.
    fn originBehindPointer(ctx: *AnalysisContext, state: *const OriginState, pointer_node: u32, fields: FieldChain) ?Origin {
        const tree = ctx.tree;
        if (tree.nodes.items(.tag)[pointer_node] != .identifier) return pointeeOrigin(ctx, state, pointer_node, fields);
        const root = pointer_node;
        if (!ctx.file.isLocalOf(root, ctx.fn_node)) return null;
        const path: Path = .{ .var_id = varOf(ctx, root) orelse return null, .fields = fields };
        const full = ctx.file.varDeclOf(root) orelse return null;
        const init_node: u32 = @intFromEnum(full.ast.init_node.unwrap() orelse return null);

        // What reinterpreted bytes hold is judged by `views.isPointerFreeRead`: a pointer among
        // them keeps the origin of the bytes.
        if (views.viewOf(ctx.file.expr(root))) |shape| switch (shape) {
            .reinterpreted_value, .syntax_node => return null,
            .sequence => |sequence| if (sequence.element == .reinterpreted) return null,
        };

        const pointee = pointeeOrigin(ctx, state, init_node, path.fields);
        switch (declaredIndirection(ctx, root)) {
            .pointer => {},
            // `len` and `ptr` are the slice's own fields; only its elements are behind it.
            .slice => if (path.fields.names[0] != element_field) return null,
            .none => if (pointee == null) return null,
        }

        var origin = state.storedBehind(path, 0);
        if (tree.tokenTag(full.ast.mut_token) == .keyword_const) {
            if (pointee) |held| origin = mergeOrigin(origin, held);
        }
        return origin;
    }

    /// What the storage that the pointer expression `expr_node` names holds at `fields`, or null
    /// when the expression is not built from addresses: `&x`, or an `if`, `switch`, `orelse`,
    /// `catch` or labeled block whose value arms all are. Storage without a tracked path holds
    /// nothing known.
    fn pointeeOrigin(ctx: *AnalysisContext, state: *const OriginState, expr_node: u32, fields: FieldChain) ?Origin {
        // The depth alone does not bound the work: each arm of a `switch` can name another one.
        var steps: u32 = 256;
        return pointeeOriginWithin(ctx, state, expr_node, fields, max_type_depth, &steps);
    }

    fn pointeeOriginWithin(ctx: *AnalysisContext, state: *const OriginState, expr_node: u32, fields: FieldChain, depth: u32, steps: *u32) ?Origin {
        if (depth == 0 or steps.* == 0) return null;
        steps.* -= 1;
        const tree = ctx.tree;
        const tags = tree.nodes.items(.tag);
        const datas = tree.nodes.items(.data);
        if (expr_node >= tags.len) return null;

        switch (tags[expr_node]) {
            .address_of => {
                const operand = readPath(ctx, @intFromEnum(datas[expr_node].node)) orelse return Origin.unknown();
                if (!state.tracksVar(operand.var_id)) return Origin.unknown();
                return state.partAt(operand, fields);
            },
            .grouped_expression => return pointeeOriginWithin(ctx, state, @intFromEnum(datas[expr_node].node_and_token[0]), fields, depth - 1, steps),
            .unwrap_optional => return pointeeOriginWithin(ctx, state, @intFromEnum(datas[expr_node].node_and_token[0]), fields, depth - 1, steps),
            .builtin_call_two, .builtin_call_two_comma => {
                const name = type_exprs.builtinCallName(tree, expr_node) orelse return null;
                if (!std.mem.eql(u8, name, "@as")) return null;
                var buffer: [2]std.zig.Ast.Node.Index = undefined;
                const params = tree.builtinCallParams(&buffer, @enumFromInt(expr_node)) orelse return null;
                return if (params.len == 2) pointeeOriginWithin(ctx, state, @intFromEnum(params[1]), fields, depth - 1, steps) else null;
            },
            .field_access => {
                const root = storageRoot(tree, expr_node) orelse return null;
                if (!ctx.file.isLocalOf(root, ctx.fn_node) or !ctx.file.isConst(ctx.file.varDeclOf(root) orelse return null)) return null;
                return pointeeOriginWithin(ctx, state, fieldInitializer(ctx, expr_node) orelse return null, fields, depth - 1, steps);
            },
            .identifier => {
                // A `var` may point to something else by now.
                if (!ctx.file.isLocalOf(expr_node, ctx.fn_node)) return null;
                const full = ctx.file.varDeclOf(expr_node) orelse return null;
                if (!ctx.file.isConst(full)) return null;
                return pointeeOriginWithin(ctx, state, @intFromEnum(full.ast.init_node.unwrap() orelse return null), fields, depth - 1, steps);
            },
            .@"if", .if_simple => {
                const full_if = tree.fullIf(@enumFromInt(expr_node)) orelse return null;
                const else_expr = full_if.ast.else_expr.unwrap() orelse return null;
                return pointeeOriginOfArms(ctx, state, &.{ @intFromEnum(full_if.ast.then_expr), @intFromEnum(else_expr) }, fields, depth, steps);
            },
            .@"switch", .switch_comma => {
                const full_switch = tree.switchFull(@enumFromInt(expr_node));
                var combined: ?Origin = null;
                for (full_switch.ast.cases) |case_node| {
                    const full_case = tree.fullSwitchCase(case_node) orelse return null;
                    const arm = pointeeOriginOfArms(ctx, state, &.{@intFromEnum(full_case.ast.target_expr)}, fields, depth, steps) orelse continue;
                    combined = if (combined) |seen| mergeOrigin(seen, arm) else arm;
                }
                return combined;
            },
            // The handler gives the type of the whole expression: when it is an address, the
            // left side is a pointer too, to storage that is not known.
            .@"orelse", .@"catch" => {
                const handler: u32 = @intFromEnum(datas[expr_node].node_and_node[1]);
                if (control_flow.neverYieldsValue(tree, handler)) return null;
                return pointeeOriginWithin(ctx, state, handler, fields, depth - 1, steps);
            },
            .block, .block_semicolon, .block_two, .block_two_semicolon => {
                if (!isLabeledBlock(tree, expr_node)) return null;
                const label = tree.tokenSlice(tree.nodes.items(.main_token)[expr_node] - 2);
                const first = tree.firstToken(@enumFromInt(expr_node));
                const last = tree.lastToken(@enumFromInt(expr_node));
                var combined: ?Origin = null;
                for (tags, 0..) |tag, i| {
                    if (tag != .@"break") continue;
                    const token = tree.firstToken(@enumFromInt(i));
                    if (token < first or token > last) continue;
                    const label_token, const value = datas[i].opt_token_and_opt_node;
                    if (!std.mem.eql(u8, tree.tokenSlice(label_token.unwrap() orelse continue), label)) continue;
                    const arm = pointeeOriginWithin(ctx, state, @intFromEnum(value.unwrap() orelse return null), fields, depth - 1, steps) orelse return null;
                    combined = if (combined) |seen| mergeOrigin(seen, arm) else arm;
                }
                return combined;
            },
            else => return null,
        }
    }

    /// The joined `pointeeOrigin` of the arms that yield a value; null when one of them is not
    /// built from addresses, or when none yields a value.
    fn pointeeOriginOfArms(ctx: *AnalysisContext, state: *const OriginState, arms: []const u32, fields: FieldChain, depth: u32, steps: *u32) ?Origin {
        var combined: ?Origin = null;
        for (arms) |arm_node| {
            if (control_flow.neverYieldsValue(ctx.tree, arm_node)) continue;
            const arm = pointeeOriginWithin(ctx, state, arm_node, fields, depth - 1, steps) orelse return null;
            combined = if (combined) |seen| mergeOrigin(seen, arm) else arm;
        }
        return combined;
    }

    /// Where the storage that `expr_node` names lives, when that is outside the frame of the
    /// analyzed function: under a parameter, under a container-level variable, or under a local
    /// `const` that is derived from one of the two. Null for anything else, also for storage whose
    /// lifetime is not known: a local `var` (it may point anywhere by the time of the store), a
    /// payload capture, the result of a call.
    ///
    /// A `threadlocal var` is left out on purpose. Every store of a frame address into one that
    /// real code showed is the entry function of a thread publishing its own frame, which lives
    /// as long as the thread and its thread-local storage do.
    ///
    /// A parameter cannot be assigned, so a store under one always goes through a pointer to
    /// memory that the caller reaches as well.
    fn outlivingStorage(ctx: *AnalysisContext, expr_node: u32, depth: u32) ?OutlivingStorage {
        if (depth == 0) return null;
        const tree = ctx.tree;
        const tags = tree.nodes.items(.tag);
        const datas = tree.nodes.items(.data);
        if (expr_node >= tags.len) return null;

        switch (tags[expr_node]) {
            .identifier => {
                if (ctx.file.paramOf(expr_node) != null) return .pointer;
                const full = ctx.file.varDeclOf(expr_node) orelse return null;
                if (!ctx.file.isLocalOf(expr_node, ctx.fn_node)) return if (full.threadlocal_token == null) .global else null;
                if (tree.tokenTag(full.ast.mut_token) != .keyword_const) return null;
                const init_node = full.ast.init_node.unwrap() orelse return null;
                return outlivingStorage(ctx, @intFromEnum(init_node), depth - 1);
            },
            .field_access => {
                const base_node: u32 = @intFromEnum(datas[expr_node].node_and_token[0]);
                // `Type.name` is a container-level declaration.
                if (ctx.file.expr(base_node).isTypeValued()) {
                    const container = ctx.file.expr(base_node).container() orelse return .global;
                    const name = identifierName(tree, datas[expr_node].node_and_token[1]) orelse return .global;
                    const decl = container.varDecl(name) orelse return .global;
                    return if (decl.threadlocal_token == null) .global else null;
                }
                return outlivingStorage(ctx, base_node, depth - 1);
            },
            .grouped_expression, .unwrap_optional => return outlivingStorage(ctx, @intFromEnum(datas[expr_node].node_and_token[0]), depth - 1),
            .array_access => return outlivingStorage(ctx, @intFromEnum(datas[expr_node].node_and_node[0]), depth - 1),
            .deref, .address_of => return outlivingStorage(ctx, @intFromEnum(datas[expr_node].node), depth - 1),
            .slice, .slice_open, .slice_sentinel => {
                const slice = tree.fullSlice(@enumFromInt(expr_node)) orelse return null;
                return outlivingStorage(ctx, @intFromEnum(slice.ast.sliced), depth - 1);
            },
            .@"orelse" => {
                const lhs, const rhs = datas[expr_node].node_and_node;
                if (!control_flow.neverYieldsValue(tree, @intFromEnum(rhs))) return null;
                return outlivingStorage(ctx, @intFromEnum(lhs), depth - 1);
            },
            .builtin_call, .builtin_call_comma, .builtin_call_two, .builtin_call_two_comma => {
                // These keep the address, or derive one in the same object.
                const name = type_exprs.builtinCallName(tree, expr_node) orelse return null;
                const address_keeping = [_][]const u8{ "@ptrCast", "@alignCast", "@constCast", "@volatileCast", "@as", "@fieldParentPtr" };
                for (address_keeping) |candidate| {
                    if (!std.mem.eql(u8, name, candidate)) continue;
                    var buf: [2]std.zig.Ast.Node.Index = undefined;
                    const params = tree.builtinCallParams(&buf, @enumFromInt(expr_node)) orelse return null;
                    if (params.len == 0) return null;
                    return outlivingStorage(ctx, @intFromEnum(params[params.len - 1]), depth - 1);
                }
                return null;
            },
            else => return null,
        }
    }

    /// True when `node` lies in the file's `pub fn main`. The frame of the program's entry point
    /// lives until the program ends, so a global may keep a pointer into it.
    fn isInProgramEntry(tree: *const std.zig.Ast, node: u32) bool {
        const token = tree.firstToken(@enumFromInt(node));
        for (tree.rootDecls()) |decl| {
            if (tree.nodes.items(.tag)[@intFromEnum(decl)] != .fn_decl) continue;
            if (token < tree.firstToken(decl) or token > tree.lastToken(decl)) continue;
            var buf: [1]std.zig.Ast.Node.Index = undefined;
            const proto = tree.fullFnProto(&buf, decl) orelse return false;
            if (proto.visib_token == null) return false;
            const name = identifierName(tree, proto.name_token orelse return false) orelse return false;
            return std.mem.eql(u8, name, "main");
        }
        return false;
    }

    /// True when the stored value is gone again on every path from the store to the exit of the
    /// function: the target is assigned once more, or the receiver gives its elements up. This
    /// is the scoped registration pattern (`self.current = &frame; defer self.current = null;`),
    /// which leaves no dangling pointer behind.
    ///
    /// A `defer` whose body undoes the store counts at the `defer` statement, and on every path
    /// when it is registered before the store in a block that contains the store. An `errdefer`
    /// does not count: it runs on error exits only.
    fn isUndoneBeforeExit(
        allocator: std.mem.Allocator,
        ctx: *AnalysisContext,
        site: StoreSite,
        store_node: u32,
        target: StoreTarget,
    ) !bool {
        var undo_nodes: std.ArrayList(ids.CfgNodeId) = .empty;
        defer undo_nodes.deinit(allocator);

        for (site.cfg.nodes.items) |node| {
            if (node.index == site.cfg_node) continue;
            const ast_node = node.ir_node.ast_node orelse continue;
            if (ast_node == store_node) continue;
            switch (node.ir_node.tag) {
                .assign, .call, .try_expr, .catch_expr => {
                    if (undoesStore(ctx.tree, ast_node, target)) try undo_nodes.append(allocator, node.index);
                },
                .defer_stmt => {
                    if (!deferUndoesStore(ctx.tree, ast_node, target)) continue;
                    if (deferCoversNode(ctx.tree, ast_node, store_node)) return true;
                    try undo_nodes.append(allocator, node.index);
                },
                else => {},
            }
        }
        if (undo_nodes.items.len == 0) return false;
        // When the storing statement itself fails, nothing is stored on its error edge.
        return !isExitReachableWithoutAnyNode(allocator, site.cfg, site.succs, site.cfg_node, undo_nodes.items, site.cfg_node, .is_passed);
    }

    /// True when the statement `stmt_node` replaces what an assignment stored, or removes
    /// elements from the receiver of a capturing call.
    fn undoesStore(tree: *const std.zig.Ast, stmt_node: u32, target: StoreTarget) bool {
        const tags = tree.nodes.items(.tag);
        if (stmt_node >= tags.len) return false;
        const assigned: ?[2]u32 = if (tags[stmt_node] == .assign) blk: {
            const lhs, const rhs = tree.nodes.items(.data)[stmt_node].node_and_node;
            break :blk .{ @intFromEnum(lhs), @intFromEnum(rhs) };
        } else null;

        switch (target.kind) {
            .assignment => {
                const pair = assigned orelse return false;
                return coversStorage(tree, pair[0], target.node, target.fields);
            },
            .receiver => {
                if (assigned) |pair| {
                    // `self.list = .empty;` and `self.list.items.len = 0;` drop the elements,
                    // `_ = self.list.pop();` is a removal whose result is discarded.
                    if (coversStorage(tree, pair[0], target.node, &.{}) or coversStorage(tree, target.node, pair[0], &.{})) return true;
                    return isRemovalCall(tree, unwrapCallNode(tree, pair[1]) orelse return false, target.node);
                }
                return isRemovalCall(tree, unwrapCallNode(tree, stmt_node) orelse return false, target.node);
            },
        }
    }

    /// Prefixes of the names of methods that take elements out of a container.
    const removal_method_prefixes = [_][]const u8{
        "pop",
        "remove",
        "swapRemove",
        "orderedRemove",
        "fetchRemove",
        "fetchSwapRemove",
        "fetchOrderedRemove",
        "clear",
        "shrink",
        "resize",
        "deinit",
    };

    fn isRemovalCall(tree: *const std.zig.Ast, call_node: u32, receiver_node: u32) bool {
        var call_buf: [1]std.zig.Ast.Node.Index = undefined;
        const call = tree.fullCall(&call_buf, @enumFromInt(call_node)) orelse return false;
        const callee: u32 = @intFromEnum(call.ast.fn_expr);
        if (tree.nodes.items(.tag)[callee] != .field_access) return false;
        const base, const name_token = tree.nodes.items(.data)[callee].node_and_token;
        const base_node: u32 = @intFromEnum(base);
        if (!coversStorage(tree, base_node, receiver_node, &.{}) or !coversStorage(tree, receiver_node, base_node, &.{})) return false;
        const name = tree.tokenSlice(name_token);
        for (removal_method_prefixes) |prefix| {
            if (std.mem.startsWith(u8, name, prefix)) return true;
        }
        return false;
    }

    /// True when the body of `defer_node` undoes the store somewhere, also under a condition:
    /// `defer switch (mode) { .expand => argv[0] = saved, .keep => {} };` restores what a store
    /// under the same condition wrote, and the two conditions are not compared.
    fn deferUndoesStore(tree: *const std.zig.Ast, defer_node: u32, target: StoreTarget) bool {
        const tags = tree.nodes.items(.tag);
        if (tags[defer_node] != .@"defer") return false;
        const body: u32 = @intFromEnum(tree.nodes.items(.data)[defer_node].node);
        // A `break` out of a labeled body can skip the statement.
        if (isLabeledBlock(tree, body)) return false;

        const first = tree.firstToken(@enumFromInt(body));
        const last = tree.lastToken(@enumFromInt(body));
        for (tags, 0..) |tag, i| {
            if (tag != .assign and !call_utils.isCallNode(tag)) continue;
            const token = tree.firstToken(@enumFromInt(i));
            if (token < first or token > last) continue;
            if (undoesStore(tree, @intCast(i), target)) return true;
        }
        return false;
    }

    /// True when `defer_node` is registered before `node`, in a block that contains `node`: its
    /// body then runs on every exit from that block after `node`.
    fn deferCoversNode(tree: *const std.zig.Ast, defer_node: u32, node: u32) bool {
        const node_token = tree.firstToken(@enumFromInt(node));
        if (tree.firstToken(@enumFromInt(defer_node)) > node_token) return false;
        return node_token < (enclosingBlock(tree, defer_node) orelse return false).end;
    }

    const TokenSpan = struct { start: u32, end: u32 };

    /// The first and the last token of the innermost block that holds `node`.
    fn enclosingBlock(tree: *const std.zig.Ast, node: u32) ?TokenSpan {
        const token = tree.firstToken(@enumFromInt(node));
        var found: ?TokenSpan = null;
        for (tree.nodes.items(.tag), 0..) |tag, i| {
            if (!ast_walk.isBlockTag(tag) or i == node) continue;
            const start = tree.firstToken(@enumFromInt(i));
            const end = tree.lastToken(@enumFromInt(i));
            if (token < start or token > end) continue;
            if (found) |known| if (end - start >= known.end - known.start) continue;
            found = .{ .start = start, .end = end };
        }
        return found;
    }

    /// The spelling of an lvalue, token by token, followed by the fields below it. Dereferences
    /// are left out: field access dereferences a pointer implicitly, so `p.*.f` and `p.f` name
    /// one storage.
    const LvalueSpelling = struct {
        tree: *const std.zig.Ast,
        token: u32,
        last_token: u32,
        fields: []const []const u8 = &.{},
        field_pos: usize = 0,
        at_field_name: bool = false,

        fn init(tree: *const std.zig.Ast, node: u32, fields: []const []const u8) LvalueSpelling {
            return .{
                .tree = tree,
                .token = tree.firstToken(@enumFromInt(node)),
                .last_token = tree.lastToken(@enumFromInt(node)),
                .fields = fields,
            };
        }

        fn next(self: *LvalueSpelling) ?[]const u8 {
            while (self.token <= self.last_token) {
                const token = self.token;
                self.token += 1;
                if (self.tree.tokenTag(token) == .period_asterisk) continue;
                return self.tree.tokenSlice(token);
            }
            if (self.field_pos == self.fields.len) return null;
            if (!self.at_field_name) {
                self.at_field_name = true;
                return ".";
            }
            self.at_field_name = false;
            self.field_pos += 1;
            return self.fields[self.field_pos - 1];
        }
    };

    /// True when the lvalue `outer` names the storage of `inner_fields` below the lvalue `inner`,
    /// or storage that holds it: `self.inner` and `self.*` hold `self.inner.ptr`.
    fn coversStorage(tree: *const std.zig.Ast, outer: u32, inner: u32, inner_fields: []const []const u8) bool {
        var outer_spelling = LvalueSpelling.init(tree, outer, &.{});
        var inner_spelling = LvalueSpelling.init(tree, inner, inner_fields);
        while (outer_spelling.next()) |outer_part| {
            const inner_part = inner_spelling.next() orelse return false;
            if (!std.mem.eql(u8, outer_part, inner_part)) return false;
        }
        const rest = inner_spelling.next() orelse return true;
        return std.mem.eql(u8, rest, ".") or std.mem.eql(u8, rest, "[");
    }

    // Built-in models of the standard containers that keep the values handed to them.

    /// Methods that copy elements out of a slice (`appendSlice`) are left out: the slice itself
    /// is not kept.
    const sequence_store_methods = [_][]const u8{
        "append",
        "appendAssumeCapacity",
        "appendBounded",
        "insert",
        "insertAssumeCapacity",
        "insertBounded",
        "add",
        "push",
        "pushBack",
        "pushBackAssumeCapacity",
        "pushBackBounded",
        "pushFront",
        "pushFrontAssumeCapacity",
        "pushFrontBounded",
    };

    const map_store_methods = [_][]const u8{
        "put",
        "putNoClobber",
        "putAssumeCapacity",
        "putAssumeCapacityNoClobber",
        "fetchPut",
        "fetchPutAssumeCapacity",
    };

    /// The indices of the arguments that a method of a standard container keeps, written to
    /// `buf`. Null when the declared type of the receiver is not a standard container or the
    /// method does not store its arguments.
    fn stdContainerStoredParams(ctx: *AnalysisContext, call_info: CallInfo, buf: *[2]u32) ?[]const u32 {
        const base_node = call_info.base_node orelse return null;
        // The method name is the cheaper test, and most calls fail it.
        const kind: std_models.Container.Kind = for ([_]std_models.Container.Kind{ .sequence, .map }) |candidate| {
            const methods: []const []const u8 = switch (candidate) {
                .sequence => &sequence_store_methods,
                .map => &map_store_methods,
            };
            for (methods) |method| {
                if (std.mem.eql(u8, call_info.method_name, method)) break;
            } else continue;
            break candidate;
        } else return null;
        const type_node = ctx.file.expr(base_node).declaredType() orelse return null;
        if ((std_models.containerOf(type_node) orelse return null).kind != kind) return null;
        const stored: usize = switch (kind) {
            .sequence => 1,
            .map => 2,
        };
        if (call_info.param_count < stored) return null;
        for (0..stored) |i| {
            buf[i] = @intCast(call_info.param_count - stored + i);
        }
        return buf[0..stored];
    }

    fn treeMainToken(tree: *const std.zig.Ast, node: u32) u32 {
        const main_tokens = tree.nodes.items(.main_token);
        if (node >= main_tokens.len) return 0;
        return main_tokens[node];
    }

    fn reportKey(call_node: u32, origin_token: u32) u64 {
        const origin = origin_token;
        return (@as(u64, call_node) << 32) | @as(u64, origin);
    }

    const EdgeRef = struct {
        to: ids.CfgNodeId,
        kind: EdgeKind,
    };

    const EdgeLists = struct {
        items: []std.ArrayList(EdgeRef),
    };

    fn buildSuccessorLists(allocator: std.mem.Allocator, cfg: *const Cfg) !EdgeLists {
        var lists = try allocator.alloc(std.ArrayList(EdgeRef), cfg.nodeCount());
        for (lists) |*list| {
            list.* = .empty;
        }
        for (cfg.edges.items) |edge| {
            const idx: usize = @intCast(ids.cfgIndex(edge.from));
            try lists[idx].append(allocator, .{ .to = edge.to, .kind = edge.kind });
        }
        return .{ .items = lists };
    }

    fn buildPredecessorLists(allocator: std.mem.Allocator, cfg: *const Cfg) !NodeLists {
        var lists = try allocator.alloc(std.ArrayList(ids.CfgNodeId), cfg.nodeCount());
        for (lists) |*list| {
            list.* = .empty;
        }
        for (cfg.edges.items) |edge| {
            const idx: usize = @intCast(ids.cfgIndex(edge.to));
            try lists[idx].append(allocator, edge.from);
        }
        return .{ .items = lists };
    }

    const NodeLists = struct {
        items: []std.ArrayList(ids.CfgNodeId),
    };

    fn deinitEdgeLists(allocator: std.mem.Allocator, lists: *EdgeLists) void {
        for (lists.items) |*list| {
            list.deinit(allocator);
        }
        allocator.free(lists.items);
    }

    fn deinitNodeLists(allocator: std.mem.Allocator, lists: *NodeLists) void {
        for (lists.items) |*list| {
            list.deinit(allocator);
        }
        allocator.free(lists.items);
    }

    fn isJoinGuaranteed(
        allocator: std.mem.Allocator,
        cfg: *const Cfg,
        succs: []std.ArrayList(EdgeRef),
        spawn_node: ids.CfgNodeId,
        join_nodes: []const ids.CfgNodeId,
        has_error_edge: bool,
        is_overwritten: bool,
    ) bool {
        if (join_nodes.len == 0) return false;
        // For `try spawn` and `spawn catch ...`, ignore the error edge from the spawn site: no
        // thread is created on that path, so join isn't required there. When a round of a loop may
        // start another thread before the join, only the first pass is without one.
        const skip_error_from = if (has_error_edge) spawn_node else null;
        // Join is guaranteed only if no path reaches exit while avoiding all join nodes.
        return !isExitReachableWithoutAnyNode(allocator, cfg, succs, spawn_node, join_nodes, skip_error_from, if (is_overwritten) .ends_search else .is_passed);
    }

    fn isExitReachableWithoutAnyNode(
        allocator: std.mem.Allocator,
        cfg: *const Cfg,
        succs: []std.ArrayList(EdgeRef),
        start: ids.CfgNodeId,
        blocked_nodes: []const ids.CfgNodeId,
        skip_error_from: ?ids.CfgNodeId,
        /// Whether a path back to `start` counts as one to the exit: a second spawn overwrites the
        /// handle of the first thread, while a second store replaces the value of the first.
        return_to_start: enum { ends_search, is_passed },
    ) bool {
        const node_count = cfg.nodeCount();
        var blocked = allocator.alloc(bool, node_count) catch return true;
        defer allocator.free(blocked);
        @memset(blocked, false);
        for (blocked_nodes) |node| {
            const idx: usize = @intCast(ids.cfgIndex(node));
            if (idx < blocked.len) {
                blocked[idx] = true;
            }
        }

        if (blocked[@intCast(ids.cfgIndex(start))]) return false;
        var is_first = true;

        var visited = allocator.alloc(bool, node_count) catch return true;
        defer allocator.free(visited);
        @memset(visited, false);

        var queue: std.ArrayList(ids.CfgNodeId) = .empty;
        defer queue.deinit(allocator);
        queue.append(allocator, start) catch return true;

        while (queue.items.len > 0) {
            const current = queue.pop() orelse break;
            if (blocked[@intCast(ids.cfgIndex(current))]) continue;
            if (current == cfg.exit) return true;
            if (!is_first and current == start and return_to_start == .ends_search) return true;
            defer is_first = false;
            const idx: usize = @intCast(ids.cfgIndex(current));
            for (succs[idx].items) |succ| {
                const succ_idx: usize = @intCast(ids.cfgIndex(succ.to));
                if (blocked[succ_idx]) continue;
                if (skip_error_from) |skip_node| {
                    if ((is_first or return_to_start == .is_passed) and current == skip_node and (succ.kind == .try_error or succ.kind == .catch_error)) continue;
                }
                if (visited[succ_idx]) continue;
                visited[succ_idx] = true;
                queue.append(allocator, succ.to) catch return true;
            }
        }

        return false;
    }

    /// True when a resource model of the config tells that the call allocates.
    fn isModeledAllocation(ctx: *AnalysisContext, call_info: CallInfo) bool {
        const config = ctx.config orelse return false;
        var return_type_str: ?[]const u8 = null;
        if (ctx.type_ctx) |type_ctx| {
            if (type_ctx.getExpressionType(call_info.call_node)) |ti| {
                return_type_str = ti.type_str;
            }
        }
        const kind = config.matchResourceModel(call_info.method_name, receiverTypeName(ctx, config.resource_models, call_info), return_type_str, call_info.fqn) orelse return false;
        return kind == .alloc;
    }
};
