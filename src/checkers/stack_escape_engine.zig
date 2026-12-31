const std = @import("std");
const log = std.log.scoped(.stack_escape_engine);
const checker_mod = @import("../checker.zig");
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
const returned_params = @import("../semantic/returned_params.zig");
const ReturnedParam = returned_params.ReturnedParam;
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

const default_helper_depth: u32 = 3;

pub const StackEscapeEngineChecker = struct {
    pub const checker: Checker = .{
        .name = "stack-escape-engine",
        .default_severity = .err,
        .checkAstFn = checkAst,
    };

    const OriginKind = enum {
        unknown,
        stack,
        static,
        heap,
    };

    const Origin = struct {
        kind: OriginKind,
        token: ?u32,

        fn unknown() Origin {
            return .{ .kind = .unknown, .token = null };
        }
    };

    /// Struct field chains longer than this are folded into their prefix of this length, which
    /// keeps the set of tracked paths finite.
    const max_path_depth = 4;

    /// Field id of a name that no tracked path contains; a read through it sees only its prefix.
    const untracked_field: u32 = std.math.maxInt(u32);

    /// Field id that stands for every element of an array, or of the memory a slice or pointer
    /// reaches, so that writing an element leaves the origin of the slice or pointer itself alone.
    const element_field: u32 = std.math.maxInt(u32) - 1;

    /// A chain of struct field names, each interned in `FieldNames`.
    const FieldChain = struct {
        len: u8 = 0,
        names: [max_path_depth]u32 = @splat(0),

        /// The chain extended by `name`, or null when it is already at `max_path_depth`.
        fn child(self: FieldChain, name: u32) ?FieldChain {
            if (self.len == max_path_depth) return null;
            var out = self;
            out.names[out.len] = name;
            out.len += 1;
            return out;
        }

        fn prefix(self: FieldChain, len: u8) FieldChain {
            var out: FieldChain = .{ .len = len };
            @memcpy(out.names[0..len], self.names[0..len]);
            return out;
        }
    };

    /// A storage location tracked by the dataflow: a variable (`h`) or a field chain under it
    /// (`h.inner.ptr`). For a pointer variable, the fields are those of its pointee.
    const Path = struct {
        var_id: ids.VarId,
        fields: FieldChain = .{},

        fn root(var_id: ids.VarId) Path {
            return .{ .var_id = var_id };
        }

        fn prefix(self: Path, len: u8) Path {
            return .{ .var_id = self.var_id, .fields = self.fields.prefix(len) };
        }

        fn parent(self: Path) Path {
            return self.prefix(self.fields.len - 1);
        }

        /// True when `self` is `ancestor` or lies under it.
        fn isWithin(self: Path, ancestor: Path) bool {
            if (self.var_id != ancestor.var_id) return false;
            if (self.fields.len < ancestor.fields.len) return false;
            const len = ancestor.fields.len;
            return std.mem.eql(u32, self.fields.names[0..len], ancestor.fields.names[0..len]);
        }

        /// `self` extended by `rel`; `clamped` tells that the result was cut at `max_path_depth`.
        fn concat(self: Path, rel: FieldChain) struct { path: Path, clamped: bool } {
            var out = self;
            for (rel.names[0..rel.len]) |name| {
                out.fields = out.fields.child(name) orelse return .{ .path = out, .clamped = true };
            }
            return .{ .path = out, .clamped = false };
        }
    };

    /// The origin of one part of a value, at `rel` below the value itself. A value is described
    /// by its own entry (empty `rel`) first, followed by entries for the fields that differ.
    const FieldOrigin = struct {
        rel: FieldChain,
        origin: Origin,
        /// Merged into what the path already holds instead of replacing it, because the
        /// field chain was cut at `max_path_depth`.
        weak: bool = false,
    };

    /// Origins per storage path. The origin at a path without an entry is that of its nearest
    /// ancestor with one (see `effective`), so an entry exists only where a field differs from
    /// the struct that holds it. `normalize` restores that invariant, which makes the
    /// representation canonical, so `eql` can compare entries directly.
    const OriginState = struct {
        allocator: std.mem.Allocator,
        origins: std.AutoHashMap(Path, Origin),

        fn init(allocator: std.mem.Allocator) OriginState {
            return .{
                .allocator = allocator,
                .origins = std.AutoHashMap(Path, Origin).init(allocator),
            };
        }

        fn deinit(self: *OriginState) void {
            self.origins.deinit();
        }

        fn clone(self: *const OriginState) !OriginState {
            return .{ .allocator = self.allocator, .origins = try self.origins.clone() };
        }

        fn eql(self: *const OriginState, other: *const OriginState) bool {
            if (self.origins.count() != other.origins.count()) return false;
            var iter = self.origins.iterator();
            while (iter.next()) |entry| {
                const other_origin = other.origins.get(entry.key_ptr.*) orelse return false;
                if (!originEqual(entry.value_ptr.*, other_origin)) return false;
            }
            return true;
        }

        /// The origin of the pointers held directly at `path`, not counting fields with an
        /// entry of their own.
        fn effective(self: *const OriginState, path: Path) Origin {
            var len = path.fields.len;
            while (true) : (len -= 1) {
                if (self.origins.get(path.prefix(len))) |origin| return origin;
                if (len == 0) return Origin.unknown();
            }
        }

        /// The origin of the whole value at `path`: its own and that of every field under it.
        fn valueAt(self: *const OriginState, path: Path) Origin {
            var result = self.effective(path);
            var iter = self.origins.iterator();
            while (iter.next()) |entry| {
                if (entry.key_ptr.fields.len > path.fields.len and entry.key_ptr.isWithin(path)) {
                    result = mergeOrigin(result, entry.value_ptr.*);
                }
            }
            return result;
        }

        fn tracksVar(self: *const OriginState, var_id: ids.VarId) bool {
            var iter = self.origins.keyIterator();
            while (iter.next()) |key| {
                if (key.var_id == var_id) return true;
            }
            return false;
        }

        /// Replaces the value at `path` with `value`, dropping what any field under `path` held.
        fn assign(self: *OriginState, path: Path, value: []const FieldOrigin) !void {
            var to_remove: std.ArrayList(Path) = .empty;
            defer to_remove.deinit(self.allocator);
            var iter = self.origins.keyIterator();
            while (iter.next()) |key| {
                if (key.isWithin(path)) try to_remove.append(self.allocator, key.*);
            }
            for (to_remove.items) |key| {
                _ = self.origins.remove(key);
            }

            // Exact parts first: a part cut at `max_path_depth` can land on the path of an exact
            // one, and must join into it rather than be replaced by it.
            for ([_]bool{ false, true }) |joining| {
                for (value) |part| {
                    const target = path.concat(part.rel);
                    if ((part.weak or target.clamped) != joining) continue;
                    const origin = if (joining) mergeOrigin(self.effective(target.path), part.origin) else part.origin;
                    try self.origins.put(target.path, origin);
                }
            }
            try self.normalize();
        }

        /// Joins `value` into what `path` already holds: the result of an assignment that may
        /// or may not have written this path.
        fn assignWeak(self: *OriginState, path: Path, value: []const FieldOrigin) !void {
            var written = try self.clone();
            defer written.deinit();
            try written.assign(path, value);
            try self.mergeWith(&written);
        }

        /// Pointwise join: every path takes the merge of its effective origin on both sides.
        fn mergeWith(self: *OriginState, other: *const OriginState) !void {
            var merged = OriginState.init(self.allocator);
            errdefer merged.deinit();

            inline for (.{ self, other }) |side| {
                var iter = side.origins.keyIterator();
                while (iter.next()) |key| {
                    if (merged.origins.contains(key.*)) continue;
                    try merged.origins.put(key.*, mergeOrigin(self.effective(key.*), other.effective(key.*)));
                }
            }
            try merged.normalize();

            self.origins.deinit();
            self.origins = merged.origins;
        }

        /// Drops entries that equal what their parent path already supplies.
        fn normalize(self: *OriginState) !void {
            var redundant: std.ArrayList(Path) = .empty;
            defer redundant.deinit(self.allocator);

            var iter = self.origins.iterator();
            while (iter.next()) |entry| {
                const key = entry.key_ptr.*;
                const inherited = if (key.fields.len == 0) Origin.unknown() else self.effective(key.parent());
                if (originEqual(entry.value_ptr.*, inherited)) try redundant.append(self.allocator, key);
            }
            for (redundant.items) |key| {
                _ = self.origins.remove(key);
            }
        }
    };

    /// Interns struct field names so paths can be compared by integer.
    const FieldNames = struct {
        allocator: std.mem.Allocator,
        ids: std.StringHashMapUnmanaged(u32) = .empty,

        fn deinit(self: *FieldNames) void {
            self.ids.deinit(self.allocator);
        }

        fn intern(self: *FieldNames, name: []const u8) !u32 {
            const entry = try self.ids.getOrPut(self.allocator, name);
            if (!entry.found_existing) entry.value_ptr.* = @intCast(self.ids.count() - 1);
            return entry.value_ptr.*;
        }

        /// The id of `name`, or `untracked_field` when no path has used it yet.
        fn lookup(self: *const FieldNames, name: []const u8) u32 {
            return self.ids.get(name) orelse untracked_field;
        }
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

        for (0..tags.len) |i| {
            if (tags[i] == .fn_decl) {
                try analyzeFunction(src, allocator, ids.astId(@intCast(i)), diagnostics, context, file, &address_taken, &call_results, &locals);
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
            allocator,
            cfg_handle.cfg,
            spawn_sites.items,
            &join_nodes,
            &detach_nodes,
            &direct_join_spawns,
            &direct_detach_spawns,
            &spawn_join_guaranteed,
        );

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
        has_try_error_edge: bool,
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
                    const call_node = unwrapCallNode(ctx.tree, ast_node) orelse continue;
                    if (isThreadSpawnCall(ctx, call_node)) {
                        const has_try_error_edge = node.ir_node.tag == .try_expr;
                        try appendSpawnSite(spawn_sites, spawn_seen, call_node, node.index, null, has_try_error_edge, ctx.allocator);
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

        const init_tag = tags[init_idx];
        const has_try_error_edge = init_tag == .@"try";
        try appendSpawnSite(spawn_sites, spawn_seen, call_node, spawn_cfg, var_id, has_try_error_edge, ctx.allocator);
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

        const var_id = varOf(ctx, lhs_node) orelse return;
        const spawn_cfg = call_cfg_map.get(call_node) orelse cfg_node;

        const rhs_tag = tags[rhs_node];
        const has_try_error_edge = rhs_tag == .@"try";
        try appendSpawnSite(spawn_sites, spawn_seen, call_node, spawn_cfg, var_id, has_try_error_edge, ctx.allocator);
    }

    fn appendSpawnSite(
        spawn_sites: *std.ArrayList(SpawnSite),
        spawn_seen: *std.AutoHashMap(u32, usize),
        call_node: u32,
        cfg_node: ids.CfgNodeId,
        thread_var: ?ids.VarId,
        has_try_error_edge: bool,
        allocator: std.mem.Allocator,
    ) !void {
        if (spawn_seen.get(call_node)) |idx| {
            var site = &spawn_sites.items[idx];
            if (site.thread_var == null and thread_var != null) {
                site.thread_var = thread_var;
            }
            if (!site.has_try_error_edge and has_try_error_edge) {
                site.has_try_error_edge = true;
            }
            return;
        }
        const idx = spawn_sites.items.len;
        try spawn_seen.put(call_node, idx);
        try spawn_sites.append(allocator, .{
            .call_node = call_node,
            .cfg_node = cfg_node,
            .thread_var = thread_var,
            .has_try_error_edge = has_try_error_edge,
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

        var stmts_buf: [ast_walk.max_block_statements]u32 = undefined;
        const stmts: []const u32 = if (ast_walk.getBlockStatements(tree, body, &stmts_buf)) |count|
            stmts_buf[0..count]
        else
            &.{body};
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
        allocator: std.mem.Allocator,
        cfg: *const Cfg,
        spawn_sites: []const SpawnSite,
        join_nodes: *std.AutoHashMap(ids.VarId, std.ArrayList(ids.CfgNodeId)),
        detach_nodes: *std.AutoHashMap(ids.VarId, std.ArrayList(ids.CfgNodeId)),
        direct_join_spawns: *std.AutoHashMap(u32, void),
        direct_detach_spawns: *std.AutoHashMap(u32, void),
        results: *std.AutoHashMap(u32, bool),
    ) !void {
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
                    if (join_nodes.get(var_id)) |list| {
                        guaranteed = isJoinGuaranteed(
                            allocator,
                            cfg,
                            succs.items,
                            site.cfg_node,
                            list.items,
                            site.has_try_error_edge,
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
                try collectValue(allocator, ctx, in_state, init_idx, declared, .{}, &value);
                try out_state.assign(Path.root(ids.varId(name_token)), value.items);
            },
            .assign => {
                const pair = datas[ast_node].node_and_node;
                const lhs_node = @intFromEnum(pair[0]);
                const rhs_node = @intFromEnum(pair[1]);
                const target = try assignTarget(ctx, lhs_node) orelse return;
                var value: std.ArrayList(FieldOrigin) = .empty;
                defer value.deinit(allocator);
                try collectValue(allocator, ctx, in_state, rhs_node, ctx.file.expr(lhs_node).declaredType(), .{}, &value);
                if (originOfIndirectRead(ctx, in_state, lhs_node)) |held| {
                    // The old value is what the pointee held there. The state would supply the
                    // origin of the pointer instead, in which the new value could get lost.
                    for (value.items) |*part| part.origin = mergeOrigin(part.origin, held);
                    try out_state.assign(target.path, value.items);
                } else if (target.strong) {
                    try out_state.assign(target.path, value.items);
                } else {
                    try out_state.assignWeak(target.path, value.items);
                }
            },
            .call => {
                if (phase == .propagate) return;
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
                if (phase == .propagate) return;
                if (unwrapCallNode(tree, ast_node)) |call_node| {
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

            const origin_token = origin.token orelse treeMainToken(ctx.tree, param_node);
            const report_key = reportKey(call_node, origin_token);
            if (reported.get(report_key) != null) continue;
            try reported.put(report_key, {});

            try emitStackEscapeDiagnostic(
                allocator,
                ctx,
                call_node,
                origin_token,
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
        var value: std.ArrayList(FieldOrigin) = .empty;
        defer value.deinit(allocator);
        try collectValue(allocator, ctx, state, expr_node, declaredReturnType(ctx), .{}, &value);
        var origin = Origin.unknown();
        for (value.items) |part| origin = mergeOrigin(origin, part.origin);
        if (origin.kind != .stack) return;

        const origin_token = origin.token orelse treeMainToken(tree, expr_node);
        const report_key = reportKey(ret_node, origin_token);
        if (reported.get(report_key) != null) return;
        try reported.put(report_key, {});

        try emitStackEscapeDiagnostic(
            allocator,
            ctx,
            ret_node,
            origin_token,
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
        origin_token: u32,
        capture_kind: EscapeCapture,
        diagnostics: *std.ArrayList(Diagnostic),
    ) CheckerError!void {
        const tree = ctx.tree;
        const main_tokens = tree.nodes.items(.main_token);
        const token_tags = tree.tokens.items(.tag);
        if (capture_node >= main_tokens.len) return;
        const capture_token = main_tokens[capture_node];
        if (capture_token >= token_tags.len) return;
        try emitEscapeAtToken(allocator, ctx, capture_token, origin_token, captureDescription(capture_kind), diagnostics);
    }

    fn emitEscapeAtToken(
        allocator: std.mem.Allocator,
        ctx: *AnalysisContext,
        capture_token: u32,
        origin_token: u32,
        capture_desc: []const u8,
        diagnostics: *std.ArrayList(Diagnostic),
    ) CheckerError!void {
        const capture_loc = ctx.src.tokenLocation(capture_token) catch |err| {
            log.warn("failed to map capture location: {}", .{err});
            return;
        };

        var related_range: ?checker_mod.SourceRange = null;
        var origin_line: usize = 1;
        var origin_col: usize = 1;
        const origin_loc = ctx.src.tokenLocation(origin_token) catch |err| {
            log.warn("failed to map origin location: {}", .{err});
            return;
        };
        origin_line = origin_loc.line;
        origin_col = origin_loc.column;
        related_range = checker_mod.SourceRange.fromSingleLocation(origin_loc);

        const message = try std.fmt.allocPrint(
            allocator,
            "Stack-backed value escapes via {s}, origin at {d}:{d}.",
            .{ capture_desc, origin_line, origin_col },
        );
        defer allocator.free(message);

        const diag = try Diagnostic.initAtLocationWithRelated(
            allocator,
            ctx.src.getFilePath(),
            "stack-escape-engine",
            .err,
            message,
            capture_loc.line,
            capture_loc.column,
            related_range,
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
                return originOfStorage(ctx, state, @intFromEnum(slice.ast.sliced), depth);
            },
            .array_access => {
                const pair = datas[expr_node].node_and_node;
                return originOfExpr(ctx, state, @intFromEnum(pair[0]), depth);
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
            .call, .call_comma, .call_one, .call_one_comma => return originFromCall(ctx, state, expr_node, depth),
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

    fn originFromCall(ctx: *AnalysisContext, state: *const OriginState, call_node: u32, depth: u32) std.mem.Allocator.Error!Origin {
        const call_info = resolveCallInfo(ctx, call_node) orelse return Origin.unknown();
        const match = resolveEscapeMatch(ctx, call_info);
        if (match) |escape| {
            if (escape.captures_into == .@"return") {
                return originFromCapturedArgs(ctx, state, call_info, escape.param_indices, depth);
            }
        }

        if (try originOfAllocation(ctx, state, call_info, depth)) |origin| {
            if (origin.kind != .heap) return origin;
            return mergeOrigin(origin, try originOfCopiedElements(ctx, state, call_node, depth));
        }

        return originOfCallResult(ctx, state, call_node, null, depth);
    }

    /// Origin of the result of a call whose function is analyzed, or of its field `field`.
    fn originOfCallResult(ctx: *AnalysisContext, state: *const OriginState, call_node: u32, field: ?[]const u8, depth: u32) std.mem.Allocator.Error!Origin {
        if (depth == 0) return Origin.unknown();
        const call = ctx.file.expr(call_node);
        const callee = call.callee() orelse return Origin.unknown();
        var combined = Origin.unknown();
        for (try ctx.call_results.get(call_node, callee, depth - 1)) |returned| {
            if (field) |name| {
                if (returned.into.below(name) == null) continue;
            }
            combined = mergeOrigin(combined, try originOfReturnedParam(ctx, state, call, callee, returned, depth - 1));
        }
        return combined;
    }

    /// Origin of what `call` returns of one parameter of the function `callee`.
    fn originOfReturnedParam(
        ctx: *AnalysisContext,
        state: *const OriginState,
        call: types.Expr,
        callee: types.Callee,
        returned: ReturnedParam,
        depth: u32,
    ) std.mem.Allocator.Error!Origin {
        const arg = callee.argument(call, returned.index) orelse return Origin.unknown();
        // A method that takes `*Self` gets the address of a receiver that is a value.
        const is_implicit_address = callee.isReceiver(returned.index) and returned.is_indirect and !arg.isIndirect() and
            (arg.tag() != .identifier or declaredIndirection(ctx, arg.node) == .none);
        if (returned.fields.len == 0) {
            if (is_implicit_address) return originFromAddressOf(ctx, state, arg.node, arg.node, depth);
            return originOfExpr(ctx, state, arg.node, depth);
        }

        const names = returned.fields.slice();
        // The body tells that `ptr` is the one of a slice only when it knows the type of the parameter.
        if (names.len == 1 and std.mem.eql(u8, names[0], "ptr") and isSequence(arg)) return originOfExpr(ctx, state, arg.node, depth);

        // The result is what a field holds. The origin of a pointer tells where the pointee
        // lives, not what its fields hold, so only a pointee that the caller names has an answer.
        // An `anytype` parameter does not tell that it is a pointer, but its argument does.
        var holder = if (is_implicit_address)
            arg
        else if (arg.tag() == .address_of)
            arg.at(arg.data().node)
        else blk: {
            var chain: FieldChain = .{};
            for (names) |name| chain = chain.child(ctx.field_names.lookup(name)) orelse break;
            if (originBehindPointer(ctx, state, arg.node, chain)) |origin| return origin;
            if (returned.is_indirect or isPointer(ctx, arg)) return Origin.unknown();
            break :blk arg;
        };
        // `.{ .buffer = &buf, .seed = &seed }`: only the field that the function returns counts.
        var fields = returned.fields.slice();
        while (fields.len > 0) : (fields = fields[1..]) {
            var buffer: [2]std.zig.Ast.Node.Index = undefined;
            if (ctx.tree.fullStructInit(&buffer, @enumFromInt(holder.node)) == null) break;
            holder = holder.at(structInitField(ctx.tree, holder.node, fields[0]) orelse return Origin.unknown());
        }
        if (fields.len == 0) return originOfExpr(ctx, state, holder.node, depth);

        const base = readPath(ctx, holder.node) orelse {
            return if (returned.is_indirect) Origin.unknown() else try originOfExpr(ctx, state, holder.node, depth);
        };
        if (chainHasUnion(ctx, holder.node)) return state.valueAt(base);
        var path = base;
        for (fields) |name| path = childPath(path, ctx.field_names.lookup(name));
        return state.valueAt(path);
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
        const base_node, const name_token = ctx.tree.nodes.items(.data)[expr_node].node_and_token;
        if (unwrapCallNode(ctx.tree, @intFromEnum(base_node))) |call_node| {
            if (ctx.tree.nodeTag(base_node) != .@"catch" and isFollowedCall(ctx, call_node)) {
                return originOfCallResult(ctx, state, call_node, identifierName(ctx.tree, name_token), depth);
            }
        }
        return originOfExpr(ctx, state, @intFromEnum(base_node), depth);
    }

    /// True when the body of the called function tells the origin of the result, rather than an
    /// escape model or an allocator.
    fn isFollowedCall(ctx: *AnalysisContext, call_node: u32) bool {
        const call_info = resolveCallInfo(ctx, call_node) orelse return false;
        return resolveEscapeMatch(ctx, call_info) == null and
            !allocator_utils.isAllocatingMethod(call_info.method_name) and
            ctx.file.expr(call_node).callee() != null;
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

    /// Appends the origins of the value of `expr_node`, placed at `rel`, keeping the struct
    /// fields of initializers and of tracked paths apart. `result_type` is the type that the place
    /// of the expression asks for, if that is known; a literal without a type takes it.
    fn collectValue(
        allocator: std.mem.Allocator,
        ctx: *AnalysisContext,
        state: *const OriginState,
        expr_node: u32,
        result_type: ?types.Expr,
        rel: FieldChain,
        out: *std.ArrayList(FieldOrigin),
    ) !void {
        const tree = ctx.tree;
        const tags = tree.nodes.items(.tag);
        const datas = tree.nodes.items(.data);
        if (result_type) |type_expr| {
            // `const n: u32 = read(&local);`: whatever the call returns, `n` is a scalar.
            if (type_expr.shape() == .pointer_free) {
                try out.append(allocator, .{ .rel = rel, .origin = Origin.unknown() });
                return;
            }
        }
        if (expr_node >= tags.len) {
            try out.append(allocator, .{ .rel = rel, .origin = Origin.unknown() });
            return;
        }

        switch (tags[expr_node]) {
            .grouped_expression => return collectValue(allocator, ctx, state, @intFromEnum(datas[expr_node].node_and_token[0]), result_type, rel, out),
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
                const literal_type = ctx.file.expr(expr_node).valueType() orelse result_type;
                for (struct_init.ast.fields) |value_node| {
                    const value_idx = @intFromEnum(value_node);
                    const field_type = initializedFieldType(ctx, literal_type, value_idx);
                    const name_token = types.structInitFieldNameToken(tree, value_idx);
                    const field_name = if (name_token) |token| identifierName(tree, token) else null;
                    const name = try ctx.field_names.intern(field_name orelse {
                        try out.append(allocator, .{ .rel = rel, .origin = try originOfExpr(ctx, state, value_idx, ctx.helper_depth), .weak = true });
                        continue;
                    });
                    if (rel.child(name)) |field_rel| {
                        try collectValue(allocator, ctx, state, value_idx, field_type, field_rel, out);
                    } else {
                        try out.append(allocator, .{ .rel = rel, .origin = try originOfExpr(ctx, state, value_idx, ctx.helper_depth), .weak = true });
                    }
                }
            },
            .identifier, .field_access => {
                const source = readPath(ctx, expr_node) orelse return appendOrigin(allocator, ctx, state, expr_node, rel, out);
                if (!state.tracksVar(source.var_id) or ctx.file.expr(expr_node).isPointerFreeRead() or originOfIndirectRead(ctx, state, expr_node) != null) {
                    return appendOrigin(allocator, ctx, state, expr_node, rel, out);
                }
                try out.append(allocator, .{ .rel = rel, .origin = state.effective(source) });
                var iter = state.origins.iterator();
                while (iter.next()) |entry| {
                    const key = entry.key_ptr.*;
                    if (key.fields.len <= source.fields.len or !key.isWithin(source)) continue;
                    var field_rel = rel;
                    var weak = false;
                    for (key.fields.names[source.fields.len..key.fields.len]) |name| {
                        field_rel = field_rel.child(name) orelse {
                            weak = true;
                            break;
                        };
                    }
                    try out.append(allocator, .{ .rel = field_rel, .origin = entry.value_ptr.*, .weak = weak });
                }
            },
            .@"try" => return collectValue(allocator, ctx, state, @intFromEnum(datas[expr_node].node), result_type, rel, out),
            .call, .call_comma, .call_one, .call_one_comma => {
                const origin = try originOfExpr(ctx, state, expr_node, ctx.helper_depth);
                const elements = try originOfCopiedElements(ctx, state, expr_node, ctx.helper_depth);
                const element_rel = rel.child(element_field);
                if (origin.kind == .stack and isFollowedCall(ctx, expr_node)) {
                    return collectCallResult(allocator, ctx, state, expr_node, rel, out);
                }
                if (origin.kind != .stack or elements.kind != .stack or element_rel == null) {
                    return out.append(allocator, .{ .rel = rel, .origin = origin });
                }
                // The copy itself is on the heap; only its elements point into the frame.
                try out.append(allocator, .{ .rel = rel, .origin = .{ .kind = .heap, .token = treeMainToken(tree, expr_node) } });
                try out.append(allocator, .{ .rel = element_rel.?, .origin = elements });
            },
            else => return appendOrigin(allocator, ctx, state, expr_node, rel, out),
        }
    }

    /// Appends what a call of an analyzed function returns, keeping the fields of the result
    /// that hold different parameters apart.
    fn collectCallResult(
        allocator: std.mem.Allocator,
        ctx: *AnalysisContext,
        state: *const OriginState,
        call_node: u32,
        rel: FieldChain,
        out: *std.ArrayList(FieldOrigin),
    ) !void {
        try out.append(allocator, .{ .rel = rel, .origin = Origin.unknown() });
        const call = ctx.file.expr(call_node);
        const callee = call.callee() orelse return;
        const depth = ctx.helper_depth;
        if (depth == 0) return;
        for (try ctx.call_results.get(call_node, callee, depth - 1)) |returned| {
            var result_rel = rel;
            for (returned.into.slice()) |name| {
                result_rel = result_rel.child(try ctx.field_names.intern(name)) orelse break;
            }
            const origin = try originOfReturnedParam(ctx, state, call, callee, returned, depth - 1);
            // Several returns may fill one field, so each joins what the others gave.
            try out.append(allocator, .{ .rel = result_rel, .origin = origin, .weak = true });
        }
    }

    fn appendOrigin(
        allocator: std.mem.Allocator,
        ctx: *AnalysisContext,
        state: *const OriginState,
        expr_node: u32,
        rel: FieldChain,
        out: *std.ArrayList(FieldOrigin),
    ) !void {
        try out.append(allocator, .{ .rel = rel, .origin = try originOfExpr(ctx, state, expr_node, ctx.helper_depth) });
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
            return allocationIndirection(ctx, @intFromEnum(init_node));
        return switch (init_type.shape()) {
            .pointer => .pointer,
            .slice => .slice,
            .pointer_free, .other => .none,
        };
    }

    /// What `expr_node` yields when it is a call of an allocating method on an allocator, with
    /// its error handled by `try` or by a `catch` that yields no value: `create` gives a pointer,
    /// the other methods a slice.
    fn allocationIndirection(ctx: *AnalysisContext, expr_node: u32) views.Indirection {
        const tree = ctx.tree;
        const tags = tree.nodes.items(.tag);
        const datas = tree.nodes.items(.data);
        var node = expr_node;
        while (node < tags.len) {
            switch (tags[node]) {
                .@"try" => node = @intFromEnum(datas[node].node),
                .grouped_expression => node = @intFromEnum(datas[node].node_and_token[0]),
                .@"catch" => {
                    if (!control_flow.neverYieldsValue(tree, @intFromEnum(datas[node].node_and_node[1]))) return .none;
                    node = @intFromEnum(datas[node].node_and_node[0]);
                },
                else => break,
            }
        }
        const call_info = resolveCallInfo(ctx, node) orelse return .none;
        if (!allocator_utils.isAllocatingMethod(call_info.method_name)) return .none;
        const allocator_node = call_info.base_node orelse return .none;
        if (allocatorMemory(ctx, allocator_node, max_type_depth) == null) return .none;
        const makes_one = std.mem.eql(u8, call_info.method_name, "create") or std.mem.eql(u8, call_info.method_name, "alignedCreate");
        return if (makes_one) .pointer else .slice;
    }

    /// True when the local `ident_node` holds the result of a call whose return type is declared
    /// in another file, such as `const keys = slice.items(.key);`. Its elements are taken to lie
    /// outside the frame: a call that indexes into its result returns a slice or pointer far more
    /// often than an array by value. A struct by value is as common as a pointer, so the address of
    /// a field of such a local is still judged as frame storage.
    fn isUnresolvedCallResult(ctx: *AnalysisContext, ident_node: u32) bool {
        const tree = ctx.tree;
        const full = ctx.file.varDeclOf(ident_node) orelse return false;
        if (full.ast.type_node != .none) return false;
        const init_node: u32 = @intFromEnum(full.ast.init_node.unwrap() orelse return false);
        if (unwrapCallNode(tree, init_node) == null) return false;
        // `make() catch @as([4]u8, @splat(0))` may yield the handler's array by value.
        if (tree.nodes.items(.tag)[init_node] == .@"catch" and
            !control_flow.neverYieldsValue(tree, @intFromEnum(tree.nodes.items(.data)[init_node].node_and_node[1]))) return false;
        return ctx.file.expr(init_node).declaredType() == null;
    }

    /// True when `expr_node` is storage in this stack frame, so that the address of one of its
    /// fields or elements points into the frame. A local, or a chain of by-value fields and array
    /// elements under one, qualifies; reaching through a pointer, a slice's elements, or a
    /// heap-backed local does not.
    fn isFrameStorage(ctx: *AnalysisContext, state: *const OriginState, expr_node: u32, access: views.Access) bool {
        const tree = ctx.tree;
        const tags = tree.nodes.items(.tag);
        const datas = tree.nodes.items(.data);
        if (expr_node >= tags.len) return false;

        switch (tags[expr_node]) {
            .identifier => {
                if (!isFrameLocal(ctx, expr_node) or isHeapBacked(ctx, state, expr_node)) return false;
                const indirection = declaredIndirection(ctx, expr_node);
                return switch (access) {
                    .field => indirection != .pointer,
                    .element => indirection == .none and !isUnresolvedCallResult(ctx, expr_node),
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
        return state.effective(Path.root(var_id)).kind == .heap;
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
                if (localArrayFieldOrigin(ctx, expr_node)) |origin| return origin;
            },
            .array_access => {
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
    fn localArrayFieldOrigin(ctx: *AnalysisContext, expr_node: u32) ?Origin {
        const tree = ctx.tree;
        const base_node = @intFromEnum(tree.nodes.items(.data)[expr_node].node_and_token[0]);
        if (!isFrameLocal(ctx, base_node)) return null;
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
        try collectValue(allocator, ctx, state, rhs_node, ctx.file.expr(lhs_node).declaredType(), .{}, &value);

        var storage: ?OutlivingStorage = null;
        for (value.items) |part| {
            if (part.origin.kind != .stack) continue;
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

            const origin_token = part.origin.token orelse treeMainToken(tree, rhs_node);
            const report_key = reportKey(assign_node, origin_token);
            if (reported.contains(report_key)) continue;
            try reported.put(report_key, {});
            try emitEscapeAtToken(
                allocator,
                ctx,
                tree.firstToken(@enumFromInt(assign_node)),
                origin_token,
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
            const origin = try originOfExpr(ctx, state, param_node, ctx.helper_depth);
            if (origin.kind != .stack) continue;

            if (undone == null) {
                undone = if (call_info.base_node) |base_node|
                    try isUndoneBeforeExit(allocator, ctx, site, call_node, .{ .kind = .receiver, .node = base_node })
                else
                    false;
            }
            if (undone == true) return;

            const origin_token = origin.token orelse treeMainToken(ctx.tree, param_node);
            const report_key = reportKey(call_node, origin_token);
            if (reported.contains(report_key)) continue;
            try reported.put(report_key, {});
            try emitStackEscapeDiagnostic(allocator, ctx, call_node, origin_token, .receiver, diagnostics);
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

        var origin = Origin.unknown();
        var len = path.fields.len;
        while (len > 0) : (len -= 1) {
            if (state.origins.get(path.prefix(len))) |stored| {
                origin = stored;
                break;
            }
        }
        var iter = state.origins.iterator();
        while (iter.next()) |entry| {
            if (entry.key_ptr.fields.len > path.fields.len and entry.key_ptr.isWithin(path)) {
                origin = mergeOrigin(origin, entry.value_ptr.*);
            }
        }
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
                return state.valueAt(operand.concat(fields).path);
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
        return !isExitReachableWithoutAnyNode(allocator, site.cfg, site.succs, site.cfg_node, undo_nodes.items, site.cfg_node);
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
        const defer_token = tree.firstToken(@enumFromInt(defer_node));
        const node_token = tree.firstToken(@enumFromInt(node));
        if (defer_token > node_token) return false;

        var block_end: ?u32 = null;
        var block_span: u32 = std.math.maxInt(u32);
        for (tree.nodes.items(.tag), 0..) |tag, i| {
            switch (tag) {
                .block, .block_semicolon, .block_two, .block_two_semicolon => {},
                else => continue,
            }
            const start = tree.firstToken(@enumFromInt(i));
            const end = tree.lastToken(@enumFromInt(i));
            if (defer_token < start or defer_token > end) continue;
            if (end - start < block_span) {
                block_span = end - start;
                block_end = end;
            }
        }
        return node_token < (block_end orelse return false);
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

    const StdContainer = enum {
        /// Keeps the last argument of a storing method.
        sequence,
        /// Keeps the last two arguments of a storing method: the key and the value.
        map,
    };

    const StdContainerName = struct {
        /// The namespace of `std` that declares the name, or null for `std` itself.
        namespace: ?[]const u8 = null,
        name: []const u8,
        kind: StdContainer,
    };

    /// The names cover the standard libraries of Zig 0.15.2, 0.16.0 and 0.17.1. The managed and
    /// the unmanaged variant of a container differ in the allocator argument only, which comes
    /// before the stored values.
    const std_containers = [_]StdContainerName{
        .{ .name = "ArrayList", .kind = .sequence },
        .{ .name = "ArrayListUnmanaged", .kind = .sequence },
        .{ .name = "ArrayListAligned", .kind = .sequence },
        .{ .name = "ArrayListAlignedUnmanaged", .kind = .sequence },
        .{ .namespace = "array_list", .name = "Managed", .kind = .sequence },
        .{ .namespace = "array_list", .name = "AlignedManaged", .kind = .sequence },
        .{ .namespace = "array_list", .name = "Aligned", .kind = .sequence },
        .{ .name = "MultiArrayList", .kind = .sequence },
        .{ .name = "SegmentedList", .kind = .sequence },
        .{ .name = "PriorityQueue", .kind = .sequence },
        .{ .name = "PriorityDequeue", .kind = .sequence },
        .{ .name = "Deque", .kind = .sequence },
        .{ .name = "HashMap", .kind = .map },
        .{ .name = "HashMapUnmanaged", .kind = .map },
        .{ .name = "AutoHashMap", .kind = .map },
        .{ .name = "AutoHashMapUnmanaged", .kind = .map },
        .{ .name = "StringHashMap", .kind = .map },
        .{ .name = "StringHashMapUnmanaged", .kind = .map },
        .{ .name = "ArrayHashMap", .kind = .map },
        .{ .name = "ArrayHashMapUnmanaged", .kind = .map },
        .{ .name = "AutoArrayHashMap", .kind = .map },
        .{ .name = "AutoArrayHashMapUnmanaged", .kind = .map },
        .{ .name = "StringArrayHashMap", .kind = .map },
        .{ .name = "StringArrayHashMapUnmanaged", .kind = .map },
        .{ .namespace = "array_hash_map", .name = "Auto", .kind = .map },
        .{ .namespace = "array_hash_map", .name = "String", .kind = .map },
        .{ .namespace = "array_hash_map", .name = "Custom", .kind = .map },
    };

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
        const kind: StdContainer = for ([_]StdContainer{ .sequence, .map }) |candidate| {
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
        if (stdContainerKind(type_node) != kind) return null;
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

    /// The kind of standard container that a type expression instantiates, such as
    /// `*std.ArrayList(T)`, also through aliases of the type or of the container function.
    fn stdContainerKind(type_expr: types.Expr) ?StdContainer {
        const function = type_expr.pointeeOrSelf().genericFunction() orelse return null;
        for (std_containers) |container| {
            const in_std = if (container.namespace) |namespace|
                function.isStdPath(&.{ namespace, container.name })
            else
                function.isStdPath(&.{container.name});
            if (in_std) return container.kind;
        }
        return null;
    }

    fn treeMainToken(tree: *const std.zig.Ast, node: u32) u32 {
        const main_tokens = tree.nodes.items(.main_token);
        if (node >= main_tokens.len) return 0;
        return main_tokens[node];
    }

    fn originEqual(a: Origin, b: Origin) bool {
        return a.kind == b.kind and a.token == b.token;
    }

    /// May-escape merge: keeps any proven stack origin, otherwise preserves known safe origins.
    /// Two origins of one kind keep the earlier token whatever their order, so that a loop which
    /// moves origins between variables cannot alternate their tokens forever.
    fn mergeOrigin(a: Origin, b: Origin) Origin {
        if (a.kind == .stack and b.kind == .stack) return .{ .kind = .stack, .token = earlierToken(a.token, b.token) };
        if (a.kind == .stack) return a;
        if (b.kind == .stack) return b;
        if (a.kind == .unknown) return b;
        if (b.kind == .unknown) return a;
        if (a.kind == b.kind) return .{ .kind = a.kind, .token = earlierToken(a.token, b.token) };
        return Origin.unknown();
    }

    fn earlierToken(a: ?u32, b: ?u32) ?u32 {
        const a_token = a orelse return b;
        const b_token = b orelse return a;
        return @min(a_token, b_token);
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
        has_try_error_edge: bool,
    ) bool {
        if (join_nodes.len == 0) return false;
        // For `try spawn`, ignore the try_error edge from the spawn site:
        // no thread is created on that error path, so join isn't required there.
        const skip_try_error_from = if (has_try_error_edge) spawn_node else null;
        // Join is guaranteed only if no path reaches exit while avoiding all join nodes.
        return !isExitReachableWithoutAnyNode(allocator, cfg, succs, spawn_node, join_nodes, skip_try_error_from);
    }

    fn isExitReachableWithoutAnyNode(
        allocator: std.mem.Allocator,
        cfg: *const Cfg,
        succs: []std.ArrayList(EdgeRef),
        start: ids.CfgNodeId,
        blocked_nodes: []const ids.CfgNodeId,
        skip_try_error_from: ?ids.CfgNodeId,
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

        var visited = allocator.alloc(bool, node_count) catch return true;
        defer allocator.free(visited);
        @memset(visited, false);

        var queue: std.ArrayList(ids.CfgNodeId) = .empty;
        defer queue.deinit(allocator);
        queue.append(allocator, start) catch return true;
        visited[@intCast(ids.cfgIndex(start))] = true;

        while (queue.items.len > 0) {
            const current = queue.pop() orelse break;
            if (blocked[@intCast(ids.cfgIndex(current))]) continue;
            if (current == cfg.exit) return true;
            const idx: usize = @intCast(ids.cfgIndex(current));
            for (succs[idx].items) |succ| {
                const succ_idx: usize = @intCast(ids.cfgIndex(succ.to));
                if (blocked[succ_idx]) continue;
                if (skip_try_error_from) |skip_node| {
                    if (current == skip_node and (succ.kind == .try_error or succ.kind == .catch_error)) continue;
                }
                if (visited[succ_idx]) continue;
                visited[succ_idx] = true;
                queue.append(allocator, succ.to) catch return true;
            }
        }

        return false;
    }

    /// Records the function's `comptime` parameters and the declared type of each parameter.
    /// Origin of the result of a call that allocates, or null when the call is not one.
    fn originOfAllocation(ctx: *AnalysisContext, state: *const OriginState, call_info: CallInfo, depth: u32) std.mem.Allocator.Error!?Origin {
        const heap: Origin = .{ .kind = .heap, .token = treeMainToken(ctx.tree, call_info.call_node) };
        if (ctx.config) |config| {
            var return_type_str: ?[]const u8 = null;
            if (ctx.type_ctx) |type_ctx| {
                if (type_ctx.getExpressionType(call_info.call_node)) |ti| {
                    return_type_str = ti.type_str;
                }
            }
            if (config.matchResourceModel(call_info.method_name, receiverTypeName(ctx, config.resource_models, call_info), return_type_str, call_info.fqn)) |kind| {
                if (kind == .alloc) return heap;
            }
        }

        const allocator_node = if (allocator_utils.isAllocatingMethod(call_info.method_name))
            call_info.base_node orelse return null
        else if (std.mem.eql(u8, call_info.method_name, "allocPrint"))
            call_utils.callParam(ctx.tree, call_info.call_node, 0) orelse return null
        else
            return null;
        return switch (allocatorMemory(ctx, allocator_node, max_type_depth) orelse return null) {
            .heap => heap,
            .unknown => Origin.unknown(),
            .buffer => |buffer_node| try originOfExpr(ctx, state, buffer_node, depth),
        };
    }

    const AllocatorMemory = union(enum) {
        /// Memory that outlives the function.
        heap,
        /// Memory of an allocator that the function made; where it lies is not known.
        unknown,
        /// Memory of a `FixedBufferAllocator` that the function made over this buffer expression.
        buffer: u32,
    };

    /// Where the memory that the allocator `expr_node` hands out lies, or null when `expr_node`
    /// is not known to be an allocator. An allocator that the function receives or finds in
    /// longer-lived storage hands out memory that outlives the function. One obtained with
    /// `x.allocator()` from a variable of the function may hand out memory of the frame, as a
    /// `FixedBufferAllocator` over a local buffer does, so it is never taken for heap memory,
    /// whatever it is named.
    fn allocatorMemory(ctx: *AnalysisContext, expr_node: u32, depth: u32) ?AllocatorMemory {
        if (depth == 0) return null;
        const tree = ctx.tree;
        const tags = tree.nodes.items(.tag);
        if (expr_node >= tags.len) return null;

        switch (tags[expr_node]) {
            .grouped_expression => {
                const inner: u32 = @intFromEnum(tree.nodes.items(.data)[expr_node].node_and_token[0]);
                return allocatorMemory(ctx, inner, depth - 1);
            },
            .identifier => {
                if (declInit(ctx, expr_node)) |init_node| {
                    if (allocatorMemory(ctx, init_node, depth - 1)) |memory| return memory;
                }
            },
            .call, .call_comma, .call_one, .call_one_comma => {
                if (allocatorProvider(ctx, expr_node)) |provider| return providerMemory(ctx, provider);
            },
            else => {},
        }
        return if (isAllocator(ctx, expr_node)) .heap else null;
    }

    fn declInit(ctx: *AnalysisContext, ident_node: u32) ?u32 {
        const full = ctx.file.varDeclOf(ident_node) orelse return null;
        return @intFromEnum(full.ast.init_node.unwrap() orelse return null);
    }

    /// The `x` of `x.allocator()`, the call that the allocator implementations of `std.heap`
    /// give out their `std.mem.Allocator` with. A method of that name which the file declares
    /// with another return type does not count.
    fn allocatorProvider(ctx: *AnalysisContext, call_node: u32) ?u32 {
        const tree = ctx.tree;
        var call_buf: [1]std.zig.Ast.Node.Index = undefined;
        const call = tree.fullCall(&call_buf, @enumFromInt(call_node)) orelse return null;
        if (call.ast.params.len != 0) return null;
        const callee: u32 = @intFromEnum(call.ast.fn_expr);
        if (tree.nodes.items(.tag)[callee] != .field_access) return null;
        const provider, const method_token = tree.nodes.items(.data)[callee].node_and_token;
        if (!std.mem.eql(u8, tree.tokenSlice(method_token), "allocator")) return null;
        if (ctx.file.expr(call_node).callReturnType()) |return_type| {
            if (!return_type.isStdAllocator()) return null;
        }
        return @intFromEnum(provider);
    }

    fn providerMemory(ctx: *AnalysisContext, provider_node: u32) AllocatorMemory {
        const tree = ctx.tree;
        const root = storageRoot(tree, provider_node) orelse return .unknown;
        // An allocator of a parameter, of a container or of another file outlives the function.
        const decl = ctx.file.declOf(root) orelse return .heap;
        switch (decl.kind) {
            .container_fn, .container_var, .param => return .heap,
            .local_var => if (!ctx.file.isLocalOf(root, ctx.fn_node)) return .heap,
            .capture => {},
        }
        if (root == provider_node) {
            if (fixedBufferOf(ctx, root)) |buffer_node| return .{ .buffer = buffer_node };
        }
        return .unknown;
    }

    /// The buffer argument when the local `ident_node` is declared as
    /// `FixedBufferAllocator.init(buffer)`, also in the decl literal form `.init(buffer)` under
    /// a type annotation.
    fn fixedBufferOf(ctx: *AnalysisContext, ident_node: u32) ?u32 {
        const tree = ctx.tree;
        const tags = tree.nodes.items(.tag);
        const full = ctx.file.varDeclOf(ident_node) orelse return null;
        const init_node = full.ast.init_node.unwrap() orelse return null;
        var call_buf: [1]std.zig.Ast.Node.Index = undefined;
        const call = tree.fullCall(&call_buf, init_node) orelse return null;
        if (call.ast.params.len != 1) return null;
        const callee: u32 = @intFromEnum(call.ast.fn_expr);
        const type_node: u32 = switch (tags[callee]) {
            .field_access => blk: {
                const base, const method_token = tree.nodes.items(.data)[callee].node_and_token;
                if (!std.mem.eql(u8, tree.tokenSlice(method_token), "init")) return null;
                break :blk @intFromEnum(base);
            },
            .enum_literal => blk: {
                if (!std.mem.eql(u8, tree.tokenSlice(tree.nodes.items(.main_token)[callee]), "init")) return null;
                break :blk @intFromEnum(full.ast.type_node.unwrap() orelse return null);
            },
            else => return null,
        };
        const name_token = switch (tags[type_node]) {
            .identifier => tree.nodes.items(.main_token)[type_node],
            .field_access => tree.nodes.items(.data)[type_node].node_and_token[1],
            else => return null,
        };
        if (!std.mem.eql(u8, tree.tokenSlice(name_token), "FixedBufferAllocator")) return null;
        return @intFromEnum(call.ast.params[0]);
    }

    /// An allocator by its name or by its declared type: a parameter, field or annotated local of
    /// type `std.mem.Allocator`, also through a file-scope alias such as
    /// `const Allocator = std.mem.Allocator;`.
    fn isAllocator(ctx: *AnalysisContext, expr_node: u32) bool {
        if (allocator_utils.isAllocatorExpr(ctx.tree, ctx.type_ctx, expr_node)) return true;
        const type_node = ctx.file.expr(expr_node).declaredType() orelse return false;
        return type_node.isStdAllocator();
    }
};

const Engine = StackEscapeEngineChecker;

test "assign joins a part cut at max_path_depth into the exact part on the same path" {
    var state = Engine.OriginState.init(std.testing.allocator);
    defer state.deinit();
    const target = Engine.Path{ .var_id = ids.varId(1), .fields = .{ .len = 3, .names = .{ 0, 1, 2, 0 } } };
    // A copy lists the parts of its source in hash-map order, so the deeper part may come first.
    const value = [_]Engine.FieldOrigin{
        .{ .rel = .{ .len = 2, .names = .{ 3, 4, 0, 0 } }, .origin = .{ .kind = .stack, .token = 7 } },
        .{ .rel = .{ .len = 1, .names = .{ 3, 0, 0, 0 } }, .origin = .{ .kind = .static, .token = 8 } },
    };
    try state.assign(target, &value);
    const landing = Engine.Path{ .var_id = ids.varId(1), .fields = .{ .len = 4, .names = .{ 0, 1, 2, 3 } } };
    try std.testing.expectEqual(Engine.OriginKind.stack, state.effective(landing).kind);
}

test "mergeOrigin does not depend on the order of its operands" {
    const pairs = [_][2]Engine.Origin{
        .{ .{ .kind = .stack, .token = 3 }, .{ .kind = .stack, .token = 9 } },
        .{ .{ .kind = .stack, .token = null }, .{ .kind = .stack, .token = 9 } },
        .{ .{ .kind = .static, .token = 3 }, .{ .kind = .static, .token = 9 } },
        .{ .{ .kind = .heap, .token = 3 }, .{ .kind = .heap, .token = 9 } },
    };
    for (pairs) |pair| {
        try std.testing.expect(Engine.originEqual(Engine.mergeOrigin(pair[0], pair[1]), Engine.mergeOrigin(pair[1], pair[0])));
    }
}

fn mergeRedundantStates(allocator: std.mem.Allocator) !void {
    var left = Engine.OriginState.init(allocator);
    defer left.deinit();
    var right = Engine.OriginState.init(allocator);
    defer right.deinit();
    try left.origins.put(Engine.Path.root(ids.varId(1)), .{ .kind = .stack, .token = 1 });
    // Equal to what the merged root supplies, so `normalize` has an entry to drop.
    try right.origins.put(.{ .var_id = ids.varId(1), .fields = .{ .len = 1 } }, .{ .kind = .stack, .token = 1 });
    try left.mergeWith(&right);
}

test "mergeWith leaves its state owning a valid map when an allocation fails" {
    try std.testing.checkAllAllocationFailures(std.testing.allocator, mergeRedundantStates, .{});
}
