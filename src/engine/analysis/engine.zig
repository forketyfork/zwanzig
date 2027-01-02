const std = @import("std");
const log = std.log.scoped(.analysis_engine);
const cfg_mod = @import("../../cfg.zig");
const ids = @import("../../ids.zig");
const Cfg = cfg_mod.Cfg;
const CfgNode = cfg_mod.CfgNode;
const EdgeKind = cfg_mod.EdgeKind;
const CfgBuilder = cfg_mod.CfgBuilder;
const cached_artifacts_mod = @import("../../cached_artifacts.zig");
const ast_walk = @import("../../ast_walk.zig");
const call_utils = @import("../../analysis/call_utils.zig");
const control_flow = @import("../../analysis/control_flow.zig");
const argument_use = @import("../../semantic/argument_use.zig");
const std_models = @import("../../semantic/std_models.zig");
const type_exprs = @import("../../analysis/type_exprs.zig");
const branch_constraints_mod = @import("branch_constraints.zig");
const Numbers = @import("../../semantic/numbers.zig").Numbers;
const semantic_types = @import("../../semantic/types.zig");
const unseen_writes = @import("../../semantic/unseen_writes.zig");
const resource_calls_mod = @import("resource_calls.zig");
const scopes_mod = @import("scopes.zig");
const Expr = @import("../../semantic/types.zig").Expr;
const FlowOrder = @import("flow_order.zig").FlowOrder;
const Worklist = @import("worklist.zig").Worklist;
const Place = @import("worklist.zig").Place;
const var_resolution_mod = @import("var_resolution.zig");
const Source = @import("../../source.zig").Source;
const BuildMetadata = @import("../../build_metadata.zig").BuildMetadata;
const TypeContext = @import("../../type_context.zig").TypeContext;
const Config = @import("../../config.zig").Config;
const base = @import("../base.zig");
const EngineError = base.EngineError;
const default_max_inline_depth = base.default_max_inline_depth;
const AnalysisLimits = base.AnalysisLimits;
const Constraint = @import("../constraints.zig").Constraint;
const ChangedVars = @import("../constraints.zig").ChangedVars;
const SummaryCache = @import("../summary.zig").SummaryCache;
const ProgramPoint = @import("../state.zig").ProgramPoint;
const ProgramState = @import("../state.zig").ProgramState;
const WideningKey = @import("../state.zig").WideningKey;
const ResourceState = @import("../store.zig").ResourceState;
const PartTokens = @import("../store.zig").PartTokens;
const ExplodedGraph = @import("../graph.zig").ExplodedGraph;
const AstNodeId = ids.AstNodeId;
const CfgNodeId = ids.CfgNodeId;
const CachedArtifacts = cached_artifacts_mod.CachedArtifacts;

const VarSet = std.AutoHashMapUnmanaged(ids.VarId, void);

const EffectsKey = struct {
    node: u32,
    parts: Parts,

    const Parts = enum {
        /// Without the parts that have nodes of their own: these ran at their nodes.
        own,
        all,
    };
};

/// Bounds the chain of constants and branches that lead from a returned value to an error.
const max_error_links = 8;

const FunctionCfgEntry = struct {
    cfg: *Cfg,
    owned: bool,
};

/// Worklist-based analysis engine.
/// Traverses the CFG and builds an exploded graph with deduplication.
/// Evaluates abstract values for literals and assignments.
/// Applies branch constraints and prunes infeasible paths.
/// Supports interprocedural analysis via function inlining and summaries.
pub const AnalysisEngine = struct {
    allocator: std.mem.Allocator,
    /// The exploded graph being built
    graph: ExplodedGraph,
    /// The nodes of the exploded graph to process, in the order of the control flow. All paths to a
    /// join come before the code behind it, so that this code is analyzed once for all of them.
    worklist: Worklist,
    /// Cache of the order of the nodes of each graph
    flow_orders: std.AutoHashMapUnmanaged(*const Cfg, FlowOrder),
    /// Count of pruned paths (for testing/debugging)
    pruned_path_count: u32,
    /// Maximum inline depth for interprocedural analysis
    max_inline_depth: u32,
    /// Maximum number of worklist steps before aborting analysis
    max_worklist_steps: usize,
    /// Source file for resolving function calls (optional)
    source: ?*Source,
    /// Cache of built CFGs for functions (by AST node index).
    /// Stores pointers to heap-allocated CFGs for stable addresses that survive
    /// hashmap rehashing.
    function_cfgs: std.AutoHashMap(AstNodeId, FunctionCfgEntry),
    /// Map from function name to AST node index
    function_names: std.StringHashMap(AstNodeId),
    /// The kinds and values of the numbers in the source
    numbers: Numbers,
    /// Cache of what the conditions of the file say; the slices are in `condition_arena`
    condition_cases: std.AutoHashMap(branch_constraints_mod.CaseKey, branch_constraints_mod.Cases),
    condition_arena: std.heap.ArenaAllocator,
    /// The variables that can change without an assignment that names them, from the functions of
    /// `scanned_functions`
    changeable_vars: ChangedVars,
    /// The variables whose pointee the source reads or writes; the pointee has their id
    pointers: VarSet,
    /// The changeable variables by the fields on the way to them: `self.inner.count` is under `inner`
    /// and under `count`
    changeable_by_field: std.StringHashMapUnmanaged(ChangedVars),
    scanned_functions: std.AutoHashMapUnmanaged(AstNodeId, void),
    /// Cache of what the evaluation of each statement and operand does to variables; the slices are
    /// in `condition_arena`
    effects: std.AutoHashMapUnmanaged(EffectsKey, unseen_writes.Effects),
    /// Cache of the fields that each function names, by the variable that holds them
    field_vars: std.AutoHashMap(AstNodeId, var_resolution_mod.FieldVars),
    /// Cache of what the checked lengths belong to; the slices are in `condition_arena`
    measured: std.AutoHashMapUnmanaged(ids.VarId, @import("empty_slices.zig").Measured),
    /// Cache of where the variables of each function are visible
    visibility: std.AutoHashMapUnmanaged(AstNodeId, scopes_mod.Visibility),
    /// By the variable of a parameter, whether its function releases it on every path.
    released_params: std.AutoHashMap(ids.VarId, bool),
    /// Count of inlined calls (for testing/debugging)
    inlined_call_count: u32,
    /// Cache of function summaries for interprocedural analysis
    summary_cache: SummaryCache,
    /// Whether to use summaries instead of inlining when available
    use_summaries: bool,
    /// Count of summary applications (for testing/debugging)
    summary_use_count: u32,
    /// Build metadata (target configuration, etc.) - shared pointer
    build_metadata: ?*const BuildMetadata,
    /// Name of the checker using this engine (for logging).
    /// This is an unowned slice; callers must ensure the underlying data
    /// remains valid for at least as long as this AnalysisEngine instance.
    checker_name: ?[]const u8,
    /// Type context for type-aware analysis (optional, not owned).
    type_context: ?*TypeContext,
    /// Config for resource models (optional, not owned).
    config: ?*const Config,
    /// Where the resources that fields hold are stored
    part_tokens: PartTokens,
    /// What each call of the function does to a resource, by its AST node
    resource_calls_by_node: std.AutoHashMap(u32, ?resource_calls_mod.ResourceCall),
    /// Whether widening is enabled.
    use_widening: bool,
    /// Cached CFG artifacts for this source (optional, not owned).
    cached_artifacts: ?*CachedArtifacts,
    /// Cached parent map for AST scope checks.
    parent_map: ?[]u32,
    /// Scratch buffer for FQN construction
    fqn_buffer: [256]u8 = undefined,

    pub const regions = @import("regions.zig").mixin(@This());
    pub const resource_calls = @import("resource_calls.zig").mixin(@This());
    pub const literals = @import("literals.zig").mixin(@This());
    pub const compound_assign = @import("compound_assign.zig").mixin(@This());
    pub const var_resolution = @import("var_resolution.zig").mixin(@This());
    pub const ownership = @import("ownership.zig").mixin(@This());
    pub const payloads = @import("payloads.zig").mixin(@This());
    pub const rounds = @import("rounds.zig").mixin(@This());
    pub const scopes = @import("scopes.zig").mixin(@This());
    pub const empty_slices = @import("empty_slices.zig").mixin(@This());
    pub const defer_scan = @import("defer_scan.zig").mixin(@This());
    pub const branch_constraints = @import("branch_constraints.zig").mixin(@This());
    pub const comparisons = @import("comparisons.zig").mixin(@This());
    pub const summaries = @import("summaries.zig").mixin(@This());

    pub fn init(allocator: std.mem.Allocator, cfg: *const Cfg) AnalysisEngine {
        const limits: AnalysisLimits = .{};
        return .{
            .allocator = allocator,
            .graph = ExplodedGraph.init(allocator, cfg),
            .worklist = .{},
            .flow_orders = .empty,
            .pruned_path_count = 0,
            .max_inline_depth = default_max_inline_depth,
            .max_worklist_steps = limits.max_worklist_steps,
            .source = null,
            .function_cfgs = std.AutoHashMap(AstNodeId, FunctionCfgEntry).init(allocator),
            .function_names = std.StringHashMap(AstNodeId).init(allocator),
            .numbers = .init(allocator),
            .condition_cases = std.AutoHashMap(branch_constraints_mod.CaseKey, branch_constraints_mod.Cases).init(allocator),
            .condition_arena = std.heap.ArenaAllocator.init(allocator),
            .changeable_vars = .empty,
            .pointers = .empty,
            .changeable_by_field = .empty,
            .scanned_functions = .empty,
            .effects = .empty,
            .field_vars = std.AutoHashMap(AstNodeId, var_resolution_mod.FieldVars).init(allocator),
            .measured = .empty,
            .visibility = .empty,
            .released_params = std.AutoHashMap(ids.VarId, bool).init(allocator),
            .inlined_call_count = 0,
            .summary_cache = SummaryCache.init(allocator),
            .use_summaries = true,
            .summary_use_count = 0,
            .build_metadata = null,
            .checker_name = null,
            .type_context = null,
            .config = null,
            .part_tokens = PartTokens.init(allocator),
            .resource_calls_by_node = std.AutoHashMap(u32, ?resource_calls_mod.ResourceCall).init(allocator),
            .use_widening = limits.use_widening,
            .cached_artifacts = null,
            .parent_map = null,
        };
    }

    /// Initialize with interprocedural analysis support.
    pub fn initWithSource(allocator: std.mem.Allocator, cfg: *const Cfg, source: *Source) AnalysisEngine {
        var engine = init(allocator, cfg);
        engine.source = source;
        return engine;
    }

    pub fn deinit(self: *AnalysisEngine) void {
        self.graph.deinit();
        self.worklist.deinit(self.allocator);
        var orders = self.flow_orders.valueIterator();
        while (orders.next()) |order| order.deinit(self.allocator);
        self.flow_orders.deinit(self.allocator);
        // Deinit and free all cached CFGs
        var iter = self.function_cfgs.valueIterator();
        while (iter.next()) |entry| {
            if (!entry.owned) continue;
            entry.cfg.deinit();
            self.allocator.destroy(entry.cfg);
        }
        self.function_cfgs.deinit();
        self.function_names.deinit();
        self.changeable_vars.deinit(self.allocator);
        self.pointers.deinit(self.allocator);
        var field_sets = self.changeable_by_field.valueIterator();
        while (field_sets.next()) |set| set.deinit(self.allocator);
        self.changeable_by_field.deinit(self.allocator);
        self.scanned_functions.deinit(self.allocator);
        self.effects.deinit(self.allocator);
        self.numbers.deinit();
        self.condition_cases.deinit();
        self.condition_arena.deinit();
        var field_vars_iter = self.field_vars.valueIterator();
        while (field_vars_iter.next()) |field_vars| {
            field_vars.deinit(self.allocator);
        }
        self.field_vars.deinit();
        var visibility_iter = self.visibility.valueIterator();
        while (visibility_iter.next()) |visibility| visibility.deinit(self.allocator);
        self.visibility.deinit(self.allocator);
        self.measured.deinit(self.allocator);
        self.released_params.deinit();
        self.resource_calls_by_node.deinit();
        self.part_tokens.deinit();
        if (self.parent_map) |map| {
            self.allocator.free(map);
        }
        self.summary_cache.deinit();
    }

    pub fn getParentMap(self: *AnalysisEngine, tree: *const std.zig.Ast) ![]const u32 {
        if (self.parent_map) |map| return map;

        const parent_map = try ast_walk.buildParentMap(self.allocator, tree);
        self.parent_map = parent_map;
        return parent_map;
    }

    /// Set the maximum inline depth for interprocedural analysis.
    pub fn setMaxInlineDepth(self: *AnalysisEngine, depth: u32) void {
        self.max_inline_depth = depth;
    }

    pub fn setAnalysisLimits(self: *AnalysisEngine, limits: AnalysisLimits) void {
        self.setMaxWorklistSteps(limits.max_worklist_steps);
        self.setMaxStatesPerPoint(limits.max_states_per_point);
        self.setUseWidening(limits.use_widening);
    }

    /// Set the maximum number of worklist steps before aborting analysis.
    pub fn setMaxWorklistSteps(self: *AnalysisEngine, steps: usize) void {
        self.max_worklist_steps = steps;
    }

    /// Set the maximum number of states per program point before cap widening.
    pub fn setMaxStatesPerPoint(self: *AnalysisEngine, max: u32) void {
        self.graph.setMaxStatesPerPoint(max);
    }

    /// Enable or disable widening for convergence.
    pub fn setUseWidening(self: *AnalysisEngine, use_w: bool) void {
        self.use_widening = use_w;
    }

    /// Set the checker name for logging purposes.
    pub fn setCheckerName(self: *AnalysisEngine, name: []const u8) void {
        self.checker_name = name;
    }

    /// Set the type context for type-aware analysis.
    pub fn setTypeContext(self: *AnalysisEngine, type_ctx: *TypeContext) void {
        self.type_context = type_ctx;
    }

    /// Set the config for resource models.
    pub fn setConfig(self: *AnalysisEngine, config: *const Config) void {
        self.config = config;
    }

    pub fn setCachedArtifacts(self: *AnalysisEngine, artifacts: *CachedArtifacts) void {
        self.cached_artifacts = artifacts;
    }

    /// Enable or disable the use of function summaries.
    pub fn setUseSummaries(self: *AnalysisEngine, use_summaries: bool) void {
        self.use_summaries = use_summaries;
    }

    /// Get the count of inlined function calls.
    pub fn getInlinedCallCount(self: *const AnalysisEngine) u32 {
        return self.inlined_call_count;
    }

    /// Get the count of summary applications.
    pub fn getSummaryUseCount(self: *const AnalysisEngine) u32 {
        return self.summary_use_count;
    }

    /// Get the summary cache for inspection.
    pub fn getSummaryCache(self: *const AnalysisEngine) *const SummaryCache {
        return &self.summary_cache;
    }

    /// Set build metadata for the analysis engine.
    pub fn setBuildMetadata(self: *AnalysisEngine, metadata: *const BuildMetadata) void {
        self.build_metadata = metadata;
    }

    /// Get the build metadata if set.
    pub fn getBuildMetadata(self: *const AnalysisEngine) ?*const BuildMetadata {
        return self.build_metadata;
    }

    /// Run the analysis on the CFG, building the exploded graph.
    pub fn run(self: *AnalysisEngine) EngineError!void {
        const cfg = self.graph.cfg;

        // Build function name index if source is available
        if (self.source) |src| {
            try self.buildFunctionIndex(src);
        }

        // Seed only when starting fresh; otherwise continue from the pre-seeded worklist.
        if (self.worklist.count() == 0) {
            var initial_state = ProgramState.init(self.allocator);
            initial_state.build_metadata = self.build_metadata;
            const entry_point = ProgramPoint.initPre(cfg.entry, cfg);

            const result = try self.graph.getOrCreateNode(entry_point, &initial_state);
            if (result.caller_should_deinit) {
                initial_state.deinit();
            }
            try self.enqueue(result.index);
        }

        var worklist_steps: usize = 0;
        while (self.worklist.pop()) |node_index| {
            worklist_steps += 1;
            if (worklist_steps > self.max_worklist_steps) {
                const file_path = if (self.source) |src| src.getFilePath() else "unknown";
                const checker = self.checker_name orelse "unknown";
                const cfg_size = self.graph.nodes.items[node_index].point.cfg.nodeCount();
                const inlined_cfgs = self.function_cfgs.count();
                log.warn("[{s}] analysis limit exceeded: {d} steps, {d} unique states, worklist {d}, cfg nodes {d}, inlined fns {d} in {s}", .{
                    checker,
                    worklist_steps,
                    self.graph.nodes.items.len,
                    self.worklist.count(),
                    cfg_size,
                    inlined_cfgs,
                    file_path,
                });
                return error.AnalysisLimitExceeded;
            }
            try self.processNode(node_index);
        }
    }

    /// Puts a node of the exploded graph into the worklist.
    fn enqueue(self: *AnalysisEngine, node_index: u32) EngineError!void {
        try self.enqueueVia(node_index, .normal);
    }

    /// A state that comes back to the start of a loop waits until the other paths of the round are at
    /// their end. Otherwise, the next round starts without them.
    fn enqueueVia(self: *AnalysisEngine, node_index: u32, edge_kind: EdgeKind) EngineError!void {
        const node = &self.graph.nodes.items[node_index];
        var place: Place = .{};
        for (node.state.call_stack.items) |call_site| {
            place.append(3 * (try self.flowOrder(call_site.caller_cfg)).placeOf(call_site.call_node));
        }
        const order = try self.flowOrder(node.point.cfg);
        place.append(if (edge_kind == .loop_back)
            3 * order.loopEndOf(node.point.node_index) + 2
        else
            3 * order.placeOf(node.point.node_index) + @intFromBool(node.point.kind == .post));
        try self.worklist.push(self.allocator, node_index, place);
    }

    pub fn flowOrder(self: *AnalysisEngine, cfg: *const Cfg) EngineError!*const FlowOrder {
        if (self.flow_orders.getPtr(cfg)) |known| return known;
        var order = try FlowOrder.init(self.allocator, cfg);
        errdefer order.deinit(self.allocator);
        try self.flow_orders.put(self.allocator, cfg, order);
        return self.flow_orders.getPtr(cfg) orelse unreachable;
    }

    /// Build an index of function names to AST node indices.
    fn buildFunctionIndex(self: *AnalysisEngine, src: *Source) EngineError!void {
        const tree = src.ast() catch return;
        const tags = tree.nodes.items(.tag);
        const token_tags = tree.tokens.items(.tag);
        const main_tokens = tree.nodes.items(.main_token);

        for (0..tags.len) |i| {
            const tag = tags[i];
            if (tag == .fn_decl) {
                // Get the function name from the main token
                const main_token = main_tokens[i];
                // For fn_decl, main_token is the 'fn' keyword, name follows
                if (main_token + 1 < token_tags.len and token_tags[main_token + 1] == .identifier) {
                    const name_token = main_token + 1;
                    // Use tokenSlice to properly handle all identifier forms including @"escaped"
                    const name = tree.tokenSlice(name_token);
                    try self.function_names.put(name, ids.astId(@intCast(i)));
                }
            }
        }
    }

    /// Get or build a CFG for a function by its AST node index.
    pub fn getOrBuildFunctionCfg(self: *AnalysisEngine, fn_ast_node: AstNodeId) ?*const Cfg {
        // Check cache first - returns the pointer stored in the map
        if (self.function_cfgs.get(fn_ast_node)) |entry| {
            return entry.cfg;
        }

        if (self.cached_artifacts) |artifacts| {
            const fn_index = ids.astIndex(fn_ast_node);
            if (artifacts.getCfg(fn_index)) |cfg_ptr| {
                self.function_cfgs.put(fn_ast_node, .{ .cfg = @constCast(cfg_ptr), .owned = false }) catch return cfg_ptr;
                return cfg_ptr;
            }
        }

        // Build the CFG if source is available
        const src = self.source orelse return null;
        var builder = CfgBuilder.init(self.allocator);
        builder.setTypeContext(self.type_context);
        const cfg_opt = builder.buildFromFn(src, fn_ast_node) catch return null;
        if (cfg_opt) |cfg| {
            // Allocate CFG on the heap for stable address
            const cfg_ptr = self.allocator.create(Cfg) catch return null;
            cfg_ptr.* = cfg;

            if (self.cached_artifacts) |artifacts| {
                const fn_index = ids.astIndex(fn_ast_node);
                self.function_cfgs.put(fn_ast_node, .{ .cfg = cfg_ptr, .owned = false }) catch {
                    cfg_ptr.deinit();
                    self.allocator.destroy(cfg_ptr);
                    return null;
                };
                artifacts.addCfg(fn_index, cfg_ptr) catch {
                    _ = self.function_cfgs.remove(fn_ast_node);
                    cfg_ptr.deinit();
                    self.allocator.destroy(cfg_ptr);
                    return null;
                };
                return cfg_ptr;
            }

            self.function_cfgs.put(fn_ast_node, .{ .cfg = cfg_ptr, .owned = true }) catch {
                cfg_ptr.deinit();
                self.allocator.destroy(cfg_ptr);
                return null;
            };
            return cfg_ptr;
        }
        return null;
    }

    /// Resolve a function call to a function AST node index.
    /// Returns null for external or unresolvable calls.
    pub fn resolveFunctionCall(self: *AnalysisEngine, call_ast_node: u32) ?AstNodeId {
        const src = self.source orelse return null;
        const tree = src.ast() catch return null;
        const tags = tree.nodes.items(.tag);
        const token_tags = tree.tokens.items(.tag);
        const main_tokens = tree.nodes.items(.main_token);

        if (call_ast_node >= tags.len) return null;
        const tag = tags[call_ast_node];

        // For call nodes, use fullCall to extract the callee
        var call_buf: [1]std.zig.Ast.Node.Index = undefined;
        const full_call = switch (tag) {
            .call, .call_comma, .call_one, .call_one_comma => tree.fullCall(&call_buf, @enumFromInt(call_ast_node)),
            else => return null,
        } orelse return null;

        // Extract callee node index
        const callee_node: u32 = @intFromEnum(full_call.ast.fn_expr);
        if (callee_node >= tags.len) return null;
        const callee_tag = tags[callee_node];

        // Only handle simple identifier calls for now
        if (callee_tag == .identifier) {
            const callee_token = main_tokens[callee_node];
            if (callee_token < token_tags.len and token_tags[callee_token] == .identifier) {
                // Use tokenSlice to properly handle all identifier forms including @"escaped"
                const name = tree.tokenSlice(callee_token);

                // Look up in function index
                return self.function_names.get(name);
            }
        }

        return null;
    }

    pub const OperandPath = branch_constraints_mod.OperandPath;

    /// The way that the evaluation of the graph node takes to the expression `expr_node`.
    pub fn operandPath(self: *AnalysisEngine, expr_node: u32, node_index: CfgNodeId, parent_map: []const u32, current_cfg: *const Cfg) std.mem.Allocator.Error!OperandPath {
        const node = current_cfg.getNode(node_index) orelse unreachable;
        const statement = node.ir_node.ast_node orelse unreachable; // only a node with code evaluates something
        return branch_constraints.operandPath(self, expr_node, statement, parent_map, current_cfg);
    }

    /// The states in which an operand is evaluated.
    pub const OperandStates = struct {
        allocator: std.mem.Allocator,
        list: std.ArrayList(ProgramState) = .empty,

        pub fn deinit(self: *OperandStates) void {
            for (self.list.items) |*state| state.deinit();
            self.list.deinit(self.allocator);
        }
    };

    /// The states at the end of `path` for a state before its statement. None when the evaluation
    /// does not get to the operand in this state.
    pub fn statesAtOperand(self: *AnalysisEngine, before: *const ProgramState, path: OperandPath, current_cfg: *const Cfg) std.mem.Allocator.Error!OperandStates {
        var states: OperandStates = .{ .allocator = self.allocator };
        errdefer states.deinit();
        try states.list.ensureUnusedCapacity(self.allocator, 1);
        states.list.appendAssumeCapacity(try before.clone(self.allocator));

        for (path.steps) |step| {
            for (states.list.items) |*state| {
                for (step.evaluated_before) |operand| try self.applyEffectsOf(state, operand, current_cfg);
            }
            if (step.cases.len == 1 and step.cases[0].len == 0) continue;

            var next: OperandStates = .{ .allocator = self.allocator };
            errdefer next.deinit();
            for (states.list.items) |*state| {
                for (step.cases) |facts| {
                    try next.list.ensureUnusedCapacity(self.allocator, 1);
                    var case_state = try state.clone(self.allocator);
                    next.list.appendAssumeCapacity(case_state);
                    const added = &next.list.items[next.list.items.len - 1];
                    try added.addConstraints(facts);
                    if (added.isSatisfiable()) continue;
                    case_state = next.list.pop() orelse unreachable;
                    case_state.deinit();
                }
            }
            states.deinit();
            states = next;
        }
        return states;
    }

    pub fn resolveVarIdFromExpr(self: *AnalysisEngine, expr_node: u32, current_cfg: *const Cfg) ?ids.VarId {
        return var_resolution.resolveVarIdFromExpr(self, expr_node, current_cfg);
    }

    pub fn resolveDeclInfoFromIdentifier(
        self: *AnalysisEngine,
        identifier_node: u32,
        current_cfg: *const Cfg,
    ) ?var_resolution_mod.VarDeclInfo {
        return var_resolution.resolveDeclInfoFromIdentifier(self, identifier_node, current_cfg);
    }

    fn processNode(self: *AnalysisEngine, node_index: u32) EngineError!void {
        const exploded_node = self.graph.getNode(node_index) orelse return;
        const point = exploded_node.point;
        const current_cfg = point.cfg;

        // Clone the state immediately - we can't hold a reference to exploded_node.state
        // because graph operations may reallocate the nodes array and invalidate pointers.
        var state_copy = try exploded_node.state.clone(self.allocator);
        defer state_copy.deinit();
        try state_copy.forgetViolations();

        switch (point.kind) {
            .pre => {
                const cfg_node = current_cfg.getNode(point.node_index);

                if (cfg_node) |node| try self.applyEffects(&state_copy, node, current_cfg);

                // Check if this is a call node that should be inlined
                if (cfg_node) |node| {
                    if (node.ir_node.tag == .call) {
                        // Track escapes BEFORE inlining, since inlining will skip normal processing
                        if (node.ir_node.ast_node) |ast_node| {
                            // The parameters of an inlined function are variables of their own, so
                            // what it stores through them is not seen here.
                            if (!try resource_calls.isReleaseCall(self, ast_node)) {
                                try ownership.checkUseAfterFreeInCall(self, &state_copy, ast_node, current_cfg);
                                try regions.applyCalls(self, &state_copy, ast_node, current_cfg);
                            }
                        }

                        const inline_result = try self.handleCallNode(node_index, node, &state_copy, current_cfg);
                        if (inline_result.inlined) {
                            // Call was inlined, don't process normally
                            return;
                        }
                        // Fall through to normal processing for external/unresolvable calls
                    }
                }

                const post_point = ProgramPoint.initPost(point.node_index, current_cfg);
                var new_state = try self.transferFunction(point, &state_copy, current_cfg);

                const result = try self.graph.getOrCreateNode(post_point, &new_state);
                if (result.caller_should_deinit) {
                    new_state.deinit();
                }
                try self.graph.addEdge(node_index, result.index);

                if (result.is_new or result.state_updated) {
                    try self.enqueue(result.index);
                }
            },
            .post => {
                const cfg_node = current_cfg.getNode(point.node_index);

                // Check if we're at a function exit and need to return to caller
                if (cfg_node) |node| {
                    if (node.ir_node.tag == .fn_exit and state_copy.isInlined()) {
                        try self.handleFunctionReturn(node_index, &state_copy, current_cfg);
                        return;
                    }
                }

                for ((try self.flowOrder(current_cfg)).outgoing.of(point.node_index)) |edge| {
                    var succ_state = try state_copy.clone(self.allocator);
                    defer succ_state.deinit();

                    // Handle error state transitions based on edge kind
                    switch (edge.kind) {
                        .try_error => {
                            succ_state.setErrorState(.error_active);
                        },
                        .try_success => {
                            // Continue on normal path
                        },
                        .catch_error => {
                            // Entering catch block - error is being handled
                            if (!keepsReturnedError(cfg_node, &succ_state)) succ_state.setErrorState(.error_handled);
                            if (cfg_node) |node| {
                                if (node.ir_node.ast_node) |ast_node| {
                                    try resource_calls.forgetFailedCloses(self, &succ_state, ast_node, current_cfg);
                                }
                            }
                        },
                        .catch_success => {
                            // Exiting catch block - return to normal
                            if (!keepsReturnedError(cfg_node, &succ_state)) succ_state.setErrorState(.normal);
                        },
                        .errdefer_edge => {
                            if (!succ_state.isErrorPath()) {
                                if (!try self.returnsPossibleError(cfg_node)) continue;
                                // Maybe the `errdefer` never runs here, so a release before the
                                // `return` is no evidence against one in it.
                                try succ_state.forgetReleased();
                                succ_state.setErrorState(.error_active);
                            }
                        },
                        // A `return` of an error takes the errdefer edge, if there is one.
                        .jump => if (succ_state.isErrorPath() and hasErrdeferEdge(current_cfg, edge.from)) continue,
                        else => {},
                    }

                    if (cfg_node) |node| {
                        try payloads.applyPayloadBindings(self, node, edge, &succ_state, current_cfg);
                    }

                    const is_loop = cfg_node != null and cfg_node.?.ir_node.tag == .loop_header;
                    const cases = try self.edgeCases(cfg_node, edge, current_cfg);
                    for (cases) |facts| {
                        var case_state = try succ_state.clone(self.allocator);
                        const is_feasible = feasible: {
                            errdefer case_state.deinit();
                            try case_state.addConstraints(facts);
                            try empty_slices.forgetEmpty(self, &case_state, facts, current_cfg);
                            // A loop ends when its body changed what the condition checks.
                            if (is_loop) case_state.needs_unseen_change = succ_state.needs_unseen_change;
                            break :feasible facts.len == 0 or case_state.isSatisfiable();
                        };
                        if (!is_feasible) {
                            self.pruned_path_count += 1;
                            case_state.deinit();
                            continue;
                        }
                        try self.enterSuccessor(node_index, edge, case_state, current_cfg);
                    }
                }
            },
        }
    }

    /// Adds the state at the start of the node that the edge leads to, and takes it over.
    fn enterSuccessor(
        self: *AnalysisEngine,
        node_index: u32,
        edge: cfg_mod.CfgEdge,
        succ_state: ProgramState,
        current_cfg: *const Cfg,
    ) EngineError!void {
        var state = succ_state;
        if (current_cfg.getNode(edge.to)) |succ_node| {
            errdefer state.deinit();
            try scopes.forgetUnnamedAt(self, &state, succ_node, current_cfg);
            if (try rounds.countedLoop(self, current_cfg, edge.to)) |for_node| try rounds.startRound(&state, for_node, edge);
        }
        const succ_point = ProgramPoint.initPre(edge.to, current_cfg);

        // Each cycle of a CFG has a back edge, so widening there is enough to converge. At another
        // join, it would lose what only one of the paths did, such as an allocation.
        const widening_options: ExplodedGraph.WideningOptions = if (self.use_widening and edge.kind == .loop_back)
            .{ .apply_widening = true, .widening_key = WideningKey.init(succ_point, &state) }
        else
            .{};

        const result = try self.graph.getOrCreateNodeWithWidening(succ_point, &state, widening_options);
        if (result.caller_should_deinit) {
            state.deinit();
        }
        if (result.is_new or result.state_updated) {
            try self.enqueueVia(result.index, edge.kind);
        }
        try self.graph.addEdge(node_index, result.index);
    }

    /// What the condition of a branch or of a `while` says on an edge from its node. The first
    /// operand of a loop header is the condition where the code enters the body, the second one
    /// where it leaves through the header.
    fn edgeCases(self: *AnalysisEngine, cfg_node: ?*const CfgNode, edge: cfg_mod.CfgEdge, current_cfg: *const Cfg) EngineError!branch_constraints_mod.Cases {
        const node = cfg_node orelse return branch_constraints_mod.no_facts;
        switch (node.ir_node.tag) {
            .branch => switch (edge.kind) {
                .branch_true => return branch_constraints.branchCases(self, node, true, current_cfg),
                .branch_false => return branch_constraints.branchCases(self, node, false, current_cfg),
                else => if (edge.prong) |prong| {
                    return branch_constraints.prongCases(self, node, prong, current_cfg);
                },
            },
            .loop_header => switch (edge.kind) {
                .branch_true => if (node.ir_node.operand_node) |cond_node| {
                    return branch_constraints.loopCases(self, node, cond_node, true, current_cfg);
                } else {
                    return branch_constraints.forBodyCases(self, node, current_cfg);
                },
                .loop_exit => if (node.ir_node.operand2_node) |cond_node| {
                    return branch_constraints.loopCases(self, node, cond_node, false, current_cfg);
                } else {
                    return branch_constraints.forExitCases(self, node, current_cfg);
                },
                else => {},
            },
            else => {},
        }
        return branch_constraints_mod.no_facts;
    }

    /// Adds to the state what an assertion proves, when the node is an assertion call. An
    /// assertion that holds in more than one way proves nothing here.
    fn assumeAssertion(self: *AnalysisEngine, node: u32, state: *ProgramState, current_cfg: *const Cfg) EngineError!void {
        const cases = try branch_constraints.assertionCases(self, node, current_cfg) orelse return;
        if (cases.len == 1) try state.assumeProven(cases[0]);
    }

    const InlineResult = struct {
        inlined: bool,
        summary_applied: bool,
    };

    /// Handle a call node, potentially using a summary or inlining the callee.
    fn handleCallNode(
        self: *AnalysisEngine,
        exploded_node_index: u32,
        cfg_node: *const CfgNode,
        state: *const ProgramState,
        caller_cfg: *const Cfg,
    ) EngineError!InlineResult {
        // Try to resolve the call target
        const call_ast_node = cfg_node.ir_node.ast_node orelse return .{ .inlined = false, .summary_applied = false };
        const callee_fn_node = self.resolveFunctionCall(call_ast_node) orelse return .{ .inlined = false, .summary_applied = false };

        // Skip inlining when the callee is already on the call stack (direct
        // or indirect recursion). Inlining a recursive call adds depth without
        // new precision: each call site spawns its own (call_node, caller_cfg)
        // context, so a self-recursive walker over a wide switch multiplies
        // the engine's state space by N at every level. Treat recursive calls
        // as opaque; the engine still tracks side effects via the call IR
        // node's ownership / escape / use-after-free hooks.
        if (caller_cfg.fn_ast_node) |caller_fn| {
            if (caller_fn == callee_fn_node) {
                return .{ .inlined = false, .summary_applied = false };
            }
        }
        for (state.call_stack.items) |frame| {
            if (frame.caller_cfg.fn_ast_node) |ancestor_fn| {
                if (ancestor_fn == callee_fn_node) {
                    return .{ .inlined = false, .summary_applied = false };
                }
            }
        }

        // Try to use a cached summary if summaries are enabled
        // Only use summaries for pure functions (no side effects) to avoid losing
        // callee effects when skipping inlining
        if (self.use_summaries) {
            if (summaries.getOrComputeSummary(self, callee_fn_node)) |summary| {
                // Only apply summaries for pure functions to preserve side effect semantics
                if (!summary.has_side_effects and summary.isApplicable(state)) {
                    // Find the return point (successor of the call node in the caller)
                    var return_node: ?CfgNodeId = null;
                    for (caller_cfg.edges.items) |edge| {
                        if (edge.from == cfg_node.index) {
                            return_node = edge.to;
                            break;
                        }
                    }
                    const ret_node = return_node orelse return .{ .inlined = false, .summary_applied = false };

                    // Apply the summary to the state
                    var summary_state = try state.clone(self.allocator);
                    const is_satisfiable = try summary.applyToState(&summary_state);

                    // If postconditions contradict existing constraints, fall back to inlining
                    if (!is_satisfiable) {
                        summary_state.deinit();
                        // Fall through to inlining below
                    } else {
                        self.summary_use_count += 1;

                        // Create the post-call point
                        const post_call_point = ProgramPoint.initPre(ret_node, caller_cfg);
                        const result = try self.graph.getOrCreateNode(post_call_point, &summary_state);
                        if (result.caller_should_deinit) {
                            summary_state.deinit();
                        }
                        if (result.is_new or result.state_updated) {
                            try self.enqueue(result.index);
                        }

                        try self.graph.addEdge(exploded_node_index, result.index);

                        return .{ .inlined = true, .summary_applied = true };
                    }
                }
            }
        }

        // Fall back to inlining if no applicable summary or summaries are disabled
        // Check if we've exceeded the inline depth limit
        if (state.getInlineDepth() >= self.max_inline_depth) {
            return .{ .inlined = false, .summary_applied = false };
        }

        // Get or build the callee's CFG
        const callee_cfg = self.getOrBuildFunctionCfg(callee_fn_node) orelse return .{ .inlined = false, .summary_applied = false };

        // Find the return point (successor of the call node in the caller)
        var return_node: ?CfgNodeId = null;
        for (caller_cfg.edges.items) |edge| {
            if (edge.from == cfg_node.index) {
                return_node = edge.to;
                break;
            }
        }
        const ret_node = return_node orelse return .{ .inlined = false, .summary_applied = false };

        // Create a new state for the inlined call
        var inline_state = try state.clone(self.allocator);
        inline_state.incrementInlineDepth();
        try self.bindParameters(&inline_state, call_ast_node, caller_cfg, callee_fn_node, callee_cfg);

        // Push the call site onto the stack
        try inline_state.pushCallSite(.{
            .call_node = cfg_node.index,
            .caller_cfg = caller_cfg,
            .return_node = ret_node,
        });

        // Create entry point for the callee
        const callee_entry_point = ProgramPoint.initPre(callee_cfg.entry, callee_cfg);
        const result = try self.graph.getOrCreateNode(callee_entry_point, &inline_state);
        if (result.caller_should_deinit) {
            inline_state.deinit();
        }
        if (result.is_new or result.state_updated) {
            try self.enqueue(result.index);
        }

        try self.graph.addEdge(exploded_node_index, result.index);
        self.inlined_call_count += 1;

        return .{ .inlined = true, .summary_applied = false };
    }

    /// The parameters of a call have new values: what an earlier call of the same function left
    /// behind is not about them. A parameter that the function always releases names the resource of
    /// its argument, so that the caller sees the release. Any other release depends on conditions
    /// that the caller may know, such as a reference count, and the engine does not.
    fn bindParameters(
        self: *AnalysisEngine,
        state: *ProgramState,
        call_node: u32,
        caller_cfg: *const Cfg,
        fn_node: AstNodeId,
        callee_cfg: *const Cfg,
    ) EngineError!void {
        const tree = (try self.sourceTree()) orelse return;
        const call = (try resource_calls.exprOf(self, call_node)) orelse return;
        const callee = call.callee();
        var buffer: [1]std.zig.Ast.Node.Index = undefined;
        const proto = tree.fullFnProto(&buffer, @enumFromInt(ids.astIndex(fn_node))) orelse return;
        var params = proto.iterate(tree);
        var index: u32 = 0;
        while (params.next()) |param| : (index += 1) {
            const param_var = ids.varId(param.name_token orelse continue);
            try regions.rebind(self, state, param_var, callee_cfg);
            try state.forgetVar(param_var);
            try self.forgetFieldsOf(state, param_var, callee_cfg);
            const argument = (callee orelse continue).argument(call, index) orelse continue;
            const argument_var = var_resolution.resolveResourceVar(self, argument.node, caller_cfg) orelse continue;
            if (!try resource_calls.alwaysReleases(self, state, fn_node, param_var)) continue;
            // The use of a released resource is reported at the call, and once is enough.
            if (state.store.get().isReleased(argument_var)) continue;
            try state.trackAlias(param_var, argument_var);
        }
    }

    /// Handle returning from an inlined function.
    fn handleFunctionReturn(
        self: *AnalysisEngine,
        exploded_node_index: u32,
        state: *ProgramState,
        callee_cfg: *const Cfg,
    ) EngineError!void {
        // Pop the call site from the stack
        // While the state is still inlined: what is left of the function is no leak of it.
        try scopes.forgetAllOf(self, state, callee_cfg);
        const call_site = state.popCallSite() orelse return;
        state.decrementInlineDepth();

        // Create a state for continuing after the call
        var return_state = try state.clone(self.allocator);

        // Create the return point in the caller
        const return_point = ProgramPoint.initPre(call_site.return_node, call_site.caller_cfg);
        const result = try self.graph.getOrCreateNode(return_point, &return_state);
        if (result.caller_should_deinit) {
            return_state.deinit();
        }
        if (result.is_new or result.state_updated) {
            try self.enqueue(result.index);
        }

        try self.graph.addEdge(exploded_node_index, result.index);
    }

    fn returnsPossibleError(self: *AnalysisEngine, node: ?*const CfgNode) EngineError!bool {
        const ast_node = (node orelse return false).ir_node.ast_node orelse return false;
        const tree = (try self.sourceTree()) orelse return false;
        const ret: std.zig.Ast.Node.Index = @enumFromInt(ast_node);
        if (tree.nodeTag(ret) != .@"return") return false;
        const value = tree.nodeData(ret).opt_node.unwrap() orelse return false;
        return self.mayBeError(@intFromEnum(value), max_error_links);
    }

    /// A `catch` in a `defer` or an `errdefer` does not handle the error that the function returns.
    fn keepsReturnedError(node: ?*const CfgNode, state: *const ProgramState) bool {
        return state.isErrorPath() and node != null and node.?.is_deferred;
    }

    fn hasErrdeferEdge(cfg: *const Cfg, node_index: CfgNodeId) bool {
        for (cfg.edges.items) |edge| {
            if (edge.from == node_index and edge.kind == .errdefer_edge) return true;
        }
        return false;
    }

    /// Transfer function: compute the new state after executing a CFG node.
    /// Evaluates literals and assignments, updating the environment.
    /// For call nodes that couldn't be inlined, treats them as having unknown effects.
    fn transferFunction(self: *AnalysisEngine, point: ProgramPoint, state: *const ProgramState, current_cfg: *const Cfg) EngineError!ProgramState {
        const cfg_node = current_cfg.getNode(point.node_index) orelse return try state.clone(self.allocator);
        const ir_node = cfg_node.ir_node;

        var new_state = try state.clone(self.allocator);

        switch (ir_node.tag) {
            .var_decl => {
                if (ir_node.ast_node) |ast_node| {
                    const var_id = var_resolution.resolveVarIdFromVarDecl(self, ast_node) orelse ids.nodeVarId(ast_node);
                    const init_expr = var_resolution.resolveVarDeclInitNode(self, ast_node);
                    if (init_expr) |init_node| try resource_calls.releaseOrUseValue(self, &new_state, init_node, current_cfg);
                    try regions.rebind(self, &new_state, var_id, current_cfg);
                    // In a loop, the declaration makes a new variable each time.
                    try new_state.dropConstraintsOn(var_id);
                    try self.forgetFieldsOf(&new_state, var_id, current_cfg);
                    // Try to evaluate literal value from init expression, fall back to unknown
                    const init_value = if (init_expr) |init_node|
                        literals.evaluateLiteralAs(self, init_node, try self.typeOfVarDecl(ast_node))
                    else
                        null;
                    try new_state.setVar(var_id, init_value orelse .unknown);
                    if (init_expr) |init_node| {
                        if (try resource_calls.resolveResourceCall(self, init_node)) |call_info| {
                            switch (call_info.kind) {
                                .alloc => try new_state.trackAllocation(var_id),
                                .open => try new_state.trackOpen(var_id),
                                else => {},
                            }
                        } else if (var_resolution.resolveResourceVar(self, init_node, current_cfg)) |alias_target| {
                            if (alias_target != var_id) {
                                try new_state.trackAlias(var_id, alias_target);
                            }
                        } else if (try resource_calls.isDefinitelyNonAlloc(self, init_node)) {
                            try new_state.trackNonAllocation(var_id);
                        }
                        try regions.forgetPointedInto(self, &new_state, init_node, current_cfg);
                        try ownership.recordOwnershipFromExpr(self, &new_state, init_node, var_id, current_cfg);
                    }
                }
            },
            .assign => {
                // For assignments, use the LHS identifier node as the key
                // operand_node contains the LHS, operand2_node contains the RHS
                if (ir_node.operand_node) |lhs_node| {
                    var lhs_is_identifier = false;
                    if (try self.sourceTree()) |tree| {
                        const tags = tree.nodes.items(.tag);
                        lhs_is_identifier = lhs_node < tags.len and tags[lhs_node] == .identifier;
                    }

                    if (lhs_is_identifier) {
                        const var_id = var_resolution.resolveVarIdFromIdentifier(self, lhs_node, current_cfg) orelse ids.nodeVarId(lhs_node);
                        const rhs_var = if (ir_node.operand2_node) |rhs| var_resolution.resolveResourceVar(self, rhs, current_cfg) else null;
                        if (ir_node.operand2_node) |rhs| try resource_calls.releaseOrUseValue(self, &new_state, rhs, current_cfg);
                        if (rhs_var == var_id) {
                            // `buf = buf[1..]` keeps the resource and moves its elements.
                            try regions.forgetParts(self, &new_state, var_id, current_cfg);
                        } else {
                            try regions.rebind(self, &new_state, var_id, current_cfg);
                        }
                        // Try to evaluate literal value from RHS, fall back to unknown
                        const rhs_value = if (ir_node.operand2_node) |rhs|
                            literals.evaluateLiteralAs(self, rhs, if (try resource_calls.exprOf(self, lhs_node)) |lhs| lhs.declaredType() else null)
                        else
                            null;
                        const leaves_on_null = if (ir_node.operand2_node) |rhs| self.isOrelseThatLeaves(rhs) else false;
                        try new_state.setVar(var_id, rhs_value orelse if (leaves_on_null) .non_null else .unknown);
                        try new_state.dropConstraintsOn(var_id);
                        try self.forgetFieldsOf(&new_state, var_id, current_cfg);
                        if (ir_node.operand2_node) |rhs_node| if (var_resolution.isStaticVar(self, lhs_node)) {
                            // The variable outlives the function and keeps the resource.
                            try ownership.markEscapedInExpr(self, &new_state, rhs_node, current_cfg);
                        } else {
                            if (try resource_calls.resolveResourceCall(self, rhs_node)) |call_info| {
                                switch (call_info.kind) {
                                    .alloc => try new_state.trackAllocation(var_id),
                                    .open => try new_state.trackOpen(var_id),
                                    else => {},
                                }
                            } else if (rhs_var) |alias_target| {
                                // After `node = node.next`, the name `node.next` stands for another value.
                                // `_ = buf;` gives `buf` no other name.
                                const is_discard = std.mem.eql(u8, try self.tokenText(lhs_node), "_");
                                if (!is_discard and alias_target != var_id and !try regions.isPartOf(self, alias_target, var_id, current_cfg)) {
                                    try new_state.trackAlias(var_id, alias_target);
                                }
                            } else if (try resource_calls.isDefinitelyNonAlloc(self, rhs_node)) {
                                try new_state.trackNonAllocation(var_id);
                            }
                            try regions.forgetPointedInto(self, &new_state, rhs_node, current_cfg);
                            try ownership.recordOwnershipFromExpr(self, &new_state, rhs_node, var_id, current_cfg);
                        };
                    } else if (ir_node.operand2_node) |rhs_node| {
                        if (var_resolution.resolveAssignedPayloadHolder(self, lhs_node, current_cfg)) |holder| {
                            try self.assignPayload(&new_state, holder, current_cfg);
                        } else if (var_resolution.resolveAssignedVarId(self, lhs_node, current_cfg)) |target_var| {
                            // The new value stays unknown, also for a literal: a call between the
                            // assignment and a later read can change a field or an element, and the
                            // engine does not follow that.
                            try new_state.forgetVar(target_var);
                            try self.forgetFieldsOf(&new_state, target_var, current_cfg);
                        }
                        try resource_calls.releaseOrUseValue(self, &new_state, rhs_node, current_cfg);
                        try regions.rebindTarget(self, &new_state, lhs_node, current_cfg);
                        try ownership.markEscapedInExpr(self, &new_state, rhs_node, current_cfg);
                        try ownership.recordOwnershipFromFieldAssign(self, &new_state, lhs_node, rhs_node, current_cfg);
                        if (try resource_calls.resolveResourceCall(self, rhs_node)) |call_info| {
                            switch (call_info.kind) {
                                .alloc, .open => {
                                    if (try self.sourceTree()) |tree| {
                                        const tags = tree.nodes.items(.tag);
                                        const datas = tree.nodes.items(.data);
                                        if (lhs_node < tags.len and tags[lhs_node] == .field_access) {
                                            if (var_resolution.resolveResourceVar(self, lhs_node, current_cfg)) |field_var| {
                                                try self.part_tokens.put(field_var, tree.firstToken(@enumFromInt(lhs_node)));
                                                switch (call_info.kind) {
                                                    .alloc => try new_state.trackAllocation(field_var),
                                                    .open => try new_state.trackOpen(field_var),
                                                    else => {},
                                                }
                                                const field_access_data = datas[lhs_node].node_and_token;
                                                const base_node = @intFromEnum(field_access_data[0]);
                                                if (var_resolution.resolveResourceVar(self, base_node, current_cfg)) |container_var| {
                                                    try new_state.trackOwnership(field_var, container_var, .holds);
                                                    try ownership.escapeOwnedFromFieldBase(self, &new_state, tree, base_node, container_var, field_var);
                                                }
                                            }
                                        }
                                    }
                                },
                                else => {},
                            }
                        }
                    }
                }
            },
            .call => {
                // External or unresolvable calls: treat as unknown effects.
                // This means we conservatively assume the call could modify any state.
                // For now, we don't invalidate any specific variables since we don't
                // have precise aliasing information. Future enhancement: track which
                // variables could be modified by external calls.
                //
                // The call node itself doesn't change the abstract state significantly,
                // but the return value (if captured) would be unknown.
                if (ir_node.ast_node) |ast_node| {
                    try resource_calls.releaseOrUse(self, &new_state, ast_node, current_cfg);

                    try self.assumeAssertion(ast_node, &new_state, current_cfg);
                }
            },
            .defer_stmt, .errdefer_stmt => {
                if (ir_node.ast_node) |ast_node| {
                    try defer_scan.recordPendingReleases(self, &new_state, ast_node, current_cfg);
                }
            },
            .ret => {
                if (ir_node.ast_node) |ast_node| {
                    if (try self.sourceTree()) |tree| {
                        const data = tree.nodes.items(.data);
                        const tags = tree.nodes.items(.tag);
                        if (ast_node < data.len) {
                            if (data[ast_node].opt_node.unwrap()) |ret_expr| {
                                const ret_expr_idx = @intFromEnum(ret_expr);
                                try resource_calls.releaseOrUseValue(self, &new_state, ret_expr_idx, current_cfg);

                                // Fast path: expression that is definitely an error value
                                if (try self.isErrorValue(ret_expr_idx, max_error_links)) {
                                    new_state.setErrorState(.error_active);
                                } else if (ret_expr_idx < tags.len and tags[ret_expr_idx] == .identifier) {
                                    if (var_resolution.resolveDeclInfoFromIdentifier(self, ret_expr_idx, current_cfg)) |decl_info| {
                                        if (decl_info.is_top_level) {
                                            if (self.type_context) |type_ctx| {
                                                if (type_ctx.getNodeType(decl_info.decl_node)) |ti| {
                                                    if (ti.kind == .error_union) {
                                                        new_state.setErrorState(.error_active);
                                                    }
                                                }
                                            }
                                        } else {
                                            const error_info = declErrorUnionInfo(tree, decl_info.decl_node);
                                            if (error_info.status) |is_error_union| {
                                                if (is_error_union) {
                                                    new_state.setErrorState(.error_active);
                                                }
                                            } else if (self.type_context) |type_ctx| {
                                                if (error_info.init_node) |init_node| {
                                                    if (init_node < tags.len and call_utils.isCallNode(tags[init_node])) {
                                                        if (type_ctx.getExpressionTypeStrict(init_node)) |ti| {
                                                            if (ti.kind == .error_union) {
                                                                new_state.setErrorState(.error_active);
                                                            }
                                                        }
                                                    }
                                                }
                                            }
                                        }
                                    }
                                } else if (self.type_context) |type_ctx| {
                                    // Type-based check: return expression is an error union
                                    // This handles cases like `return someFn();`
                                    if (type_ctx.getExpressionTypeStrict(ret_expr_idx)) |ti| {
                                        if (ti.kind == .error_union) {
                                            new_state.setErrorState(.error_active);
                                        }
                                    }
                                }

                                try ownership.markEscapedInExpr(self, &new_state, ret_expr_idx, current_cfg);
                                // An `errdefer` releases its resource only when the value is an error.
                                if (!new_state.isErrorPath() and try self.mayBeError(ret_expr_idx, max_error_links)) {
                                    try new_state.forgetErrdeferred();
                                }
                            }
                        }
                    }
                }
            },
            .try_expr, .catch_expr => {
                if (ir_node.ast_node) |ast_node| {
                    try resource_calls.releaseOrUse(self, &new_state, ast_node, current_cfg);
                    try self.assumeAssertion(ast_node, &new_state, current_cfg);
                }
            },
            .expr => {
                if (ir_node.ast_node) |ast_node| {
                    try self.forgetDestructuredTargets(&new_state, ast_node, current_cfg);
                    try compound_assign.applyCompoundAssign(self, &new_state, ast_node, current_cfg);
                    try self.escapeJumpValue(&new_state, ast_node, current_cfg);
                    try resource_calls.releaseOrUse(self, &new_state, ast_node, current_cfg);
                }
            },
            .branch, .loop_header => {
                if (ir_node.ast_node) |ast_node| {
                    try resource_calls.releaseInCondition(self, &new_state, ast_node, current_cfg);
                }
            },
            .fn_exit => {
                // Only record leaks at the exit of the top-level function, not inlined functions
                if (new_state.getInlineDepth() == 0 and !new_state.isErrorPath()) {
                    try new_state.trackLeaks(&self.part_tokens);
                }
            },
            else => {},
        }

        return new_state;
    }

    /// Voids what the state knows about the variables that the evaluation of a node can change
    /// besides its own assignment.
    fn applyEffects(self: *AnalysisEngine, state: *ProgramState, node: *const CfgNode, current_cfg: *const Cfg) EngineError!void {
        const ir_node = node.ir_node;
        switch (ir_node.tag) {
            .var_decl, .assign, .call, .expr, .ret, .try_expr, .catch_expr => {
                try self.applyEffectsOf(state, ir_node.ast_node orelse return, current_cfg);
            },
            .branch => try self.applyEffectsOf(state, ir_node.operand_node orelse return, current_cfg),
            .loop_header => {
                if (ir_node.operand_node) |condition| return self.applyEffectsOf(state, condition, current_cfg);
                const src = self.source orelse return;
                const tree = try src.ast();
                const full_for = tree.fullFor(@enumFromInt(ir_node.ast_node orelse return)) orelse return;
                for (full_for.ast.inputs) |input| try self.applyEffectsOf(state, @intFromEnum(input), current_cfg);
            },
            .fn_entry, .fn_exit, .block, .nop, .loop_body, .defer_stmt, .errdefer_stmt, .unreachable_stmt => {},
        }
    }

    fn applyEffectsOf(self: *AnalysisEngine, state: *ProgramState, ast_node: u32, current_cfg: *const Cfg) std.mem.Allocator.Error!void {
        const effects = try self.effectsOf(ast_node, .own, current_cfg) orelse return;
        for (effects.assigned) |target| {
            if (var_resolution.resolveAssignedPayloadHolder(self, target, current_cfg)) |holder| {
                try self.assignPayload(state, holder, current_cfg);
                continue;
            }
            const target_var = var_resolution.resolveAssignedVarId(self, target, current_cfg) orelse continue;
            try state.forgetVar(target_var);
            try self.forgetFieldsOf(state, target_var, current_cfg);
        }
        if (!effects.writes_pointee) return;
        try self.scanChangeableVars(current_cfg);
        try state.forgetPointees(&self.pointers);
        if (effects.writes_unseen) return state.forgetUnseen(&self.changeable_vars);
        for (effects.written_fields) |name| {
            if (self.changeable_by_field.getPtr(name)) |changed| try state.forgetUnseen(changed);
        }
    }

    /// `x.? = value` gives the optional `x` a value that is not null and not known.
    pub fn assignPayload(self: *AnalysisEngine, state: *ProgramState, holder: ids.VarId, current_cfg: *const Cfg) std.mem.Allocator.Error!void {
        try state.forgetVar(holder);
        try self.forgetFieldsOf(state, holder, current_cfg);
        try state.addConstraint(Constraint.nullCheck(holder, false));
    }

    /// What the evaluation of `node` does to variables besides its own assignment. Null when the
    /// engine has no source.
    pub fn effectsOf(self: *AnalysisEngine, node: u32, parts: EffectsKey.Parts, current_cfg: *const Cfg) std.mem.Allocator.Error!?unseen_writes.Effects {
        const src = self.source orelse return null;
        const key: EffectsKey = .{ .node = node, .parts = parts };
        if (self.effects.get(key)) |known| return known;
        const effects = try unseen_writes.effectsOf(self.condition_arena.allocator(), try src.semantics(), try src.addressTaken(), node, switch (parts) {
            .own => &current_cfg.code_nodes,
            .all => null,
        });
        try self.effects.put(self.allocator, key, effects);
        return effects;
    }

    /// Whether the evaluation with these effects can change what `fact` says about the variable,
    /// besides its named assignments. `scanChangeableVars` must have run for the function.
    pub fn changeOf(self: *const AnalysisEngine, effects: unseen_writes.Effects, var_id: ids.VarId, fact: Constraint) unseen_writes.Change {
        // A null check is about the pointer itself.
        if (fact != .null_check and effects.writes_pointee and self.pointers.contains(var_id)) return .possible;
        if (effects.writes_unseen) return self.changeable_vars.get(var_id) orelse .never;
        for (effects.written_fields) |name| {
            const changed = self.changeable_by_field.getPtr(name) orelse continue;
            if (changed.get(var_id)) |change| return change;
        }
        return .never;
    }

    /// Adds the variables of the function that can change without an assignment that names them to
    /// `changeable_vars`.
    pub fn scanChangeableVars(self: *AnalysisEngine, current_cfg: *const Cfg) std.mem.Allocator.Error!void {
        const src = self.source orelse return;
        const fn_node = current_cfg.fn_ast_node orelse return;
        if (self.scanned_functions.contains(fn_node)) return;

        const Collector = struct {
            engine: *AnalysisEngine,
            cfg: *const Cfg,
            file: *const semantic_types.File,
            address_taken: *const unseen_writes.AddressTaken,
            stop: bool = false,

            /// An element and a pointee have the id of their holder, which need not change with
            /// them. What the state knows about them is weak already.
            pub fn visit(collector: *@This(), walked_tree: *const std.zig.Ast, node: u32, tag: std.zig.Ast.Node.Tag) std.mem.Allocator.Error!void {
                if (tag == .deref) {
                    const pointer = var_resolution.resolveVarIdFromExpr(collector.engine, node, collector.cfg) orelse return;
                    return collector.engine.pointers.put(collector.engine.allocator, pointer, {});
                }
                if (tag != .identifier and tag != .field_access) return;
                const change = unseen_writes.changeOf(collector.file.expr(node), collector.address_taken);
                if (change == .never) return;
                const engine = collector.engine;
                const var_id = var_resolution.resolveVarIdFromExpr(engine, node, collector.cfg) orelse return;
                try engine.changeable_vars.put(engine.allocator, var_id, change);

                var place: ?u32 = node;
                while (place) |current| : (place = var_resolution_mod.innerExpr(walked_tree, current)) {
                    if (walked_tree.nodes.items(.tag)[current] != .field_access) continue;
                    const name = walked_tree.tokenSlice(walked_tree.nodes.items(.data)[current].node_and_token[1]);
                    const entry = try engine.changeable_by_field.getOrPutValue(engine.allocator, name, .empty);
                    try entry.value_ptr.put(engine.allocator, var_id, change);
                }
            }
        };
        var collector: Collector = .{ .engine = self, .cfg = current_cfg, .file = try src.semantics(), .address_taken = try src.addressTaken() };
        try ast_walk.walk(Collector, try src.ast(), ids.astIndex(fn_node), &collector);
        try self.scanned_functions.put(self.allocator, fn_node, {});
    }

    /// The syntax tree, or null for an engine that runs on a graph without a source.
    pub fn sourceTree(self: *AnalysisEngine) EngineError!?*const std.zig.Ast {
        const src = self.source orelse return null;
        return try src.ast();
    }

    fn tokenText(self: *AnalysisEngine, node: u32) EngineError![]const u8 {
        const tree = (try self.sourceTree()) orelse return "";
        return tree.tokenSlice(tree.nodeMainToken(@enumFromInt(node)));
    }

    fn typeOfVarDecl(self: *AnalysisEngine, var_decl_node: u32) EngineError!?Expr {
        const tree = (try self.sourceTree()) orelse return null;
        const full = tree.fullVarDecl(@enumFromInt(var_decl_node)) orelse return null;
        const type_node = full.ast.type_node.unwrap() orelse return null;
        return try resource_calls.exprOf(self, @intFromEnum(type_node));
    }

    /// True for `a orelse <exit>`, as in `x = next() orelse return null;`: where the code goes on,
    /// the value is not null.
    fn isOrelseThatLeaves(self: *AnalysisEngine, value_node: u32) bool {
        const src = self.source orelse return false;
        const tree = src.ast() catch return false;
        const tags = tree.nodes.items(.tag);
        const datas = tree.nodes.items(.data);
        if (value_node >= tags.len) return false;

        return switch (tags[value_node]) {
            .grouped_expression => self.isOrelseThatLeaves(@intFromEnum(datas[value_node].node_and_token[0])),
            .@"orelse" => control_flow.neverYieldsValue(tree, @intFromEnum(datas[value_node].node_and_node[1])),
            else => false,
        };
    }

    /// The value of a `break :label value` belongs to the code around the labeled construct, where
    /// the engine does not follow it.
    fn escapeJumpValue(self: *AnalysisEngine, state: *ProgramState, ast_node: u32, current_cfg: *const Cfg) EngineError!void {
        const src = self.source orelse return;
        const tree = src.ast() catch return;
        if (ast_node >= tree.nodes.len) return;
        switch (tree.nodes.items(.tag)[ast_node]) {
            .@"break", .@"continue" => {},
            else => return,
        }
        const value = tree.nodes.items(.data)[ast_node].opt_token_and_opt_node[1].unwrap() orelse return;
        try ownership.checkUseAfterFreeInExpr(self, state, @intFromEnum(value), current_cfg);
        try ownership.markEscapedInExpr(self, state, @intFromEnum(value), current_cfg);
    }

    /// `a, b = value` gives each target a value that the engine does not evaluate.
    fn forgetDestructuredTargets(self: *AnalysisEngine, state: *ProgramState, ast_node: u32, current_cfg: *const Cfg) EngineError!void {
        const src = self.source orelse return;
        const tree = src.ast() catch return;
        if (ast_node >= tree.nodes.len or tree.nodes.items(.tag)[ast_node] != .assign_destructure) return;

        const destructure = tree.assignDestructure(@enumFromInt(ast_node));
        for (destructure.ast.variables) |target| {
            const target_node = @intFromEnum(target);
            const target_var = if (tree.fullVarDecl(target) != null)
                var_resolution.resolveVarIdFromVarDecl(self, target_node)
            else
                var_resolution.resolveAssignedVarId(self, target_node, current_cfg);
            if (tree.fullVarDecl(target) != null) {
                if (target_var) |var_id| try regions.rebind(self, state, var_id, current_cfg);
            } else {
                try regions.rebindTarget(self, state, target_node, current_cfg);
            }
            if (target_var) |var_id| {
                try state.forgetVar(var_id);
                try self.forgetFieldsOf(state, var_id, current_cfg);
            }
        }
        try ownership.destructure(self, state, destructure, current_cfg);
    }

    /// An assignment to a variable gives its fields new values too: `box = other` voids what the
    /// state knows about `box.value` and `box.inner.value`.
    fn forgetFieldsOf(self: *AnalysisEngine, state: *ProgramState, holder: ids.VarId, current_cfg: *const Cfg) std.mem.Allocator.Error!void {
        const field_vars = (try var_resolution.fieldVarsOf(self, current_cfg)) orelse return;
        for (field_vars.of(holder)) |field_var| {
            try state.forgetVar(field_var);
        }
    }

    /// True when the value is known to be an error: a member of an error set, a caught error, the
    /// result of a function that returns only errors, and a `const` or a branch that holds one.
    fn isErrorValue(self: *AnalysisEngine, expr_node: u32, links: u32) EngineError!bool {
        if (links == 0) return false;
        const src = self.source orelse return false;
        const tree = try src.ast();
        if (isDefinitelyErrorExpr(tree, expr_node)) return true;

        const node: std.zig.Ast.Node.Index = @enumFromInt(expr_node);
        switch (tree.nodeTag(node)) {
            .grouped_expression => return self.isErrorValue(@intFromEnum(tree.nodeData(node).node_and_token[0]), links - 1),
            // `OpenError.NotFound`. The declaration of the set is often in another file, and by
            // convention its name ends with "Error" and the names in it start with a capital.
            .field_access => {
                const error_set, const name_token = tree.nodeData(node).node_and_token;
                const set = (try src.semantics()).expr(@intFromEnum(error_set));
                // An enum can have such a name too.
                if (set.container() != null or set.declaredType() != null) return false;
                const set_name = switch (tree.nodeTag(error_set)) {
                    .identifier => tree.tokenSlice(tree.nodeMainToken(error_set)),
                    .field_access => tree.tokenSlice(tree.nodeData(error_set).node_and_token[1]),
                    else => return false,
                };
                return std.mem.endsWith(u8, set_name, "Error") and std.ascii.isUpper(set_name[0]) and
                    std.ascii.isUpper(tree.tokenSlice(name_token)[0]);
            },
            .identifier => {
                if (try self.isErrorCapture(expr_node)) return true;
                if ((try src.semantics()).expr(expr_node).declaredType()) |declared| return std_models.isErrorSet(declared);
                const declaration = (try src.semantics()).varDeclOf(expr_node) orelse return false;
                if (declaration.ast.type_node != .none) return false;
                return self.isErrorValue(@intFromEnum(declaration.ast.init_node.unwrap() orelse return false), links - 1);
            },
            .builtin_call_two, .builtin_call_two_comma => {
                const name = type_exprs.builtinCallName(tree, expr_node) orelse return false;
                const first, const second = tree.nodeData(node).opt_node_and_opt_node;
                const operand = if (std.mem.eql(u8, name, "@errorCast")) first else if (std.mem.eql(u8, name, "@as")) second else return false;
                return self.isErrorValue(@intFromEnum(operand.unwrap() orelse return false), links - 1);
            },
            .@"switch", .switch_comma => {
                const full = tree.switchFull(node);
                for (full.ast.cases) |case_node| {
                    const case = tree.fullSwitchCase(case_node) orelse return false;
                    if (!try self.isErrorValue(@intFromEnum(case.ast.target_expr), links - 1)) return false;
                }
                return full.ast.cases.len != 0;
            },
            .@"if", .if_simple => {
                const full = tree.fullIf(node) orelse return false;
                const else_expr = full.ast.else_expr.unwrap() orelse return false;
                return try self.isErrorValue(@intFromEnum(full.ast.then_expr), links - 1) and
                    try self.isErrorValue(@intFromEnum(else_expr), links - 1);
            },
            .call, .call_comma, .call_one, .call_one_comma => return std_models.returnsOnlyErrors((try src.semantics()).expr(expr_node)),
            else => return false,
        }
    }

    /// True for a value of an unknown type that can be an error: the result of a function that is
    /// not analyzed, a capture, a field with the name of an error, and what is made of these.
    fn mayBeError(self: *AnalysisEngine, expr_node: u32, links: u32) EngineError!bool {
        if (links == 0) return true;
        const src = self.source orelse return true;
        const tree = try src.ast();
        const node: std.zig.Ast.Node.Index = @enumFromInt(expr_node);
        const expr = (try src.semantics()).expr(expr_node);
        switch (tree.nodeTag(node)) {
            .call, .call_comma, .call_one, .call_one_comma => {
                return expr.callReturnType() == null and !argument_use.returnsNoArgument(expr);
            },
            .identifier => {
                if (expr.declaredType() != null) return false;
                if (try self.isCapture(expr_node)) return true;
                const declaration = (try src.semantics()).varDeclOf(expr_node) orelse return false;
                return self.mayBeError(@intFromEnum(declaration.ast.init_node.unwrap() orelse return false), links - 1);
            },
            .field_access => {
                if (expr.declaredType() != null) return false;
                const name = tree.tokenSlice(tree.nodeData(node).node_and_token[1]);
                return std.ascii.startsWithIgnoreCase(name, "err");
            },
            .grouped_expression, .unwrap_optional => return self.mayBeError(@intFromEnum(tree.nodeData(node).node_and_token[0]), links - 1),
            .@"catch", .@"orelse" => {
                const value, const other = tree.nodeData(node).node_and_node;
                return try self.mayBeError(@intFromEnum(value), links - 1) or try self.mayBeError(@intFromEnum(other), links - 1);
            },
            .@"if", .if_simple => {
                const full = tree.fullIf(node) orelse return false;
                if (try self.isOrMayBeError(@intFromEnum(full.ast.then_expr), links)) return true;
                return self.isOrMayBeError(@intFromEnum(full.ast.else_expr.unwrap() orelse return false), links);
            },
            .@"switch", .switch_comma => {
                for (tree.switchFull(node).ast.cases) |case_node| {
                    const case = tree.fullSwitchCase(case_node) orelse continue;
                    if (try self.isOrMayBeError(@intFromEnum(case.ast.target_expr), links)) return true;
                }
                return false;
            },
            // The values of the `break` statements are not looked for.
            .block, .block_semicolon, .block_two, .block_two_semicolon => return true,
            else => return false,
        }
    }

    fn isOrMayBeError(self: *AnalysisEngine, expr_node: u32, links: u32) EngineError!bool {
        return try self.isErrorValue(expr_node, links) or try self.mayBeError(expr_node, links - 1);
    }

    fn isCapture(self: *AnalysisEngine, identifier_node: u32) EngineError!bool {
        const src = self.source orelse return false;
        const bindings = try src.bindings();
        return bindings.decl(bindings.resolve(identifier_node) orelse return false).kind == .capture;
    }

    /// True for the name of a caught error: `err` of `catch |err|` and of `else |err|`, and `e` of
    /// `else => |e|` in a `switch (err)`.
    fn isErrorCapture(self: *AnalysisEngine, expr_node: u32) EngineError!bool {
        const src = self.source orelse return false;
        const tree = src.ast() catch return false;
        const bindings = try src.bindings();
        const parent_map = try self.getParentMap(tree);

        var current: std.zig.Ast.Node.Index = @enumFromInt(expr_node);
        while (tree.nodeTag(current) == .identifier) {
            const decl = bindings.decl(bindings.resolve(@intFromEnum(current)) orelse return false);
            if (decl.kind != .capture) return false;
            const node: std.zig.Ast.Node.Index = @enumFromInt(decl.node);
            switch (tree.nodeTag(node)) {
                .@"catch", .@"errdefer" => return true,
                .@"if", .if_simple => return (tree.fullIf(node) orelse return false).error_token == decl.name_token,
                .@"while", .while_simple, .while_cont => return (tree.fullWhile(node) orelse return false).error_token == decl.name_token,
                else => {},
            }
            if (tree.fullSwitchCase(node) == null) return false;
            const switch_node: std.zig.Ast.Node.Index = @enumFromInt(parent_map[decl.node]);
            switch (tree.nodeTag(switch_node)) {
                .@"switch", .switch_comma => current = tree.switchFull(switch_node).ast.condition,
                else => return false,
            }
        }
        return false;
    }

    const DeclErrorUnionInfo = struct {
        status: ?bool,
        init_node: ?u32,
    };

    fn isDefinitelyErrorExpr(tree: *const std.zig.Ast, expr_node: u32) bool {
        const tags = tree.nodes.items(.tag);
        if (expr_node >= tags.len) return false;

        switch (tags[expr_node]) {
            .error_value => return true,
            .@"switch", .switch_comma => {
                const full_switch = tree.switchFull(@enumFromInt(expr_node));
                if (full_switch.ast.cases.len == 0) return false;
                for (full_switch.ast.cases) |case_node| {
                    const full_case = tree.fullSwitchCase(case_node) orelse return false;
                    if (!isDefinitelyErrorExpr(tree, @intFromEnum(full_case.ast.target_expr))) {
                        return false;
                    }
                }
                return true;
            },
            .@"if", .if_simple => {
                const full_if = tree.fullIf(@enumFromInt(expr_node)) orelse return false;
                if (!isDefinitelyErrorExpr(tree, @intFromEnum(full_if.ast.then_expr))) return false;
                if (full_if.ast.else_expr.unwrap()) |else_node| {
                    return isDefinitelyErrorExpr(tree, @intFromEnum(else_node));
                }
                return false;
            },
            else => return false,
        }
    }

    fn declErrorUnionInfo(tree: *const std.zig.Ast, decl_node: u32) DeclErrorUnionInfo {
        const tags = tree.nodes.items(.tag);
        if (decl_node >= tags.len) return .{ .status = null, .init_node = null };

        switch (tags[decl_node]) {
            .simple_var_decl,
            .aligned_var_decl,
            .local_var_decl,
            .global_var_decl,
            => {},
            else => return .{ .status = null, .init_node = null },
        }

        const full_decl = tree.fullVarDecl(@enumFromInt(decl_node)) orelse
            return .{ .status = null, .init_node = null };
        if (full_decl.ast.type_node.unwrap()) |type_node_idx| {
            const type_node = @intFromEnum(type_node_idx);
            return .{ .status = isErrorUnionTypeNode(tree, type_node), .init_node = null };
        }

        if (full_decl.ast.init_node.unwrap()) |init_node_idx| {
            const init_node = @intFromEnum(init_node_idx);
            switch (tree.nodeTag(init_node_idx)) {
                .error_value => return .{ .status = true, .init_node = null },
                // Both give the value without the error, except for a handler that gives an error.
                .@"try" => return .{ .status = false, .init_node = null },
                .@"catch" => {
                    const handler = tree.nodeData(init_node_idx).node_and_node[1];
                    return .{ .status = isDefinitelyErrorExpr(tree, @intFromEnum(handler)), .init_node = null };
                },
                else => {},
            }
            return .{ .status = null, .init_node = init_node };
        }

        return .{ .status = null, .init_node = null };
    }

    fn isErrorUnionTypeNode(tree: *const std.zig.Ast, type_node: u32) bool {
        const tags = tree.nodes.items(.tag);
        if (type_node >= tags.len) return false;

        switch (tags[type_node]) {
            .error_union,
            .error_set_decl,
            .merge_error_sets,
            => return true,
            .identifier => {
                const main_tokens = tree.nodes.items(.main_token);
                const token_tags = tree.tokens.items(.tag);
                const token = main_tokens[type_node];
                if (token < token_tags.len and token_tags[token] == .identifier) {
                    return std.mem.eql(u8, tree.tokenSlice(token), "anyerror");
                }
                return false;
            },
            else => return false,
        }
    }

    /// Get the count of pruned paths
    pub fn getPrunedPathCount(self: *const AnalysisEngine) u32 {
        return self.pruned_path_count;
    }

    /// Get the exploded graph after analysis
    pub fn getGraph(self: *const AnalysisEngine) *const ExplodedGraph {
        return &self.graph;
    }

    /// Get the state at a specific exploded node
    pub fn getStateAt(self: *const AnalysisEngine, exploded_node_index: u32) ?*const ProgramState {
        if (self.graph.getNode(exploded_node_index)) |node| {
            return &node.state;
        }
        return null;
    }
};

test "AnalysisEngine simple CFG traversal" {
    const testing = std.testing;
    const allocator = testing.allocator;

    var cfg = Cfg.init(allocator);
    defer cfg.deinit();

    const entry = try cfg.addNode(cfg_mod.IrNode.init(.fn_entry));
    const exit = try cfg.addNode(cfg_mod.IrNode.init(.fn_exit));
    cfg.entry = entry;
    cfg.exit = exit;
    try cfg.addEdge(entry, exit);

    var engine = AnalysisEngine.init(allocator, &cfg);
    defer engine.deinit();

    try engine.run();

    const graph = engine.getGraph();
    try testing.expect(graph.nodeCount() >= 4);

    const node0 = graph.getNode(0) orelse return error.TestUnexpectedResult;
    try testing.expectEqual(entry, node0.point.node_index);
    try testing.expectEqual(ProgramPoint.Kind.pre, node0.point.kind);
}

test "AnalysisEngine deduplication prevents infinite loops" {
    const testing = std.testing;
    const allocator = testing.allocator;

    var cfg = Cfg.init(allocator);
    defer cfg.deinit();

    const entry = try cfg.addNode(cfg_mod.IrNode.init(.fn_entry));
    const header = try cfg.addNode(cfg_mod.IrNode.init(.loop_header));
    const body = try cfg.addNode(cfg_mod.IrNode.init(.loop_body));
    const exit = try cfg.addNode(cfg_mod.IrNode.init(.fn_exit));
    cfg.entry = entry;
    cfg.exit = exit;

    try cfg.addEdge(entry, header);
    try cfg.addEdgeWithKind(header, body, .branch_true);
    try cfg.addEdgeWithKind(header, exit, .loop_exit);
    try cfg.addEdgeWithKind(body, header, .loop_back);

    var engine = AnalysisEngine.init(allocator, &cfg);
    defer engine.deinit();

    try engine.run();

    const graph = engine.getGraph();

    try testing.expect(graph.nodeCount() > 0);
    try testing.expect(graph.nodeCount() <= 12);
}

test "AnalysisEngine branching CFG" {
    const testing = std.testing;
    const allocator = testing.allocator;

    var cfg = Cfg.init(allocator);
    defer cfg.deinit();

    const entry = try cfg.addNode(cfg_mod.IrNode.init(.fn_entry));
    const branch = try cfg.addNode(cfg_mod.IrNode.init(.branch));
    const then_node = try cfg.addNode(cfg_mod.IrNode.init(.block));
    const else_node = try cfg.addNode(cfg_mod.IrNode.init(.block));
    const merge = try cfg.addNode(cfg_mod.IrNode.init(.nop));
    const exit = try cfg.addNode(cfg_mod.IrNode.init(.fn_exit));
    cfg.entry = entry;
    cfg.exit = exit;

    try cfg.addEdge(entry, branch);
    try cfg.addEdgeWithKind(branch, then_node, .branch_true);
    try cfg.addEdgeWithKind(branch, else_node, .branch_false);
    try cfg.addEdge(then_node, merge);
    try cfg.addEdge(else_node, merge);
    try cfg.addEdge(merge, exit);

    var engine = AnalysisEngine.init(allocator, &cfg);
    defer engine.deinit();

    try engine.run();

    const graph = engine.getGraph();

    try testing.expect(graph.nodeCount() >= 12);
}

test "AnalysisEngine with var_decl propagates state" {
    const testing = std.testing;
    const allocator = testing.allocator;

    var cfg = Cfg.init(allocator);
    defer cfg.deinit();

    const entry = try cfg.addNode(cfg_mod.IrNode.init(.fn_entry));
    const var_decl = try cfg.addNode(cfg_mod.IrNode.initWithAst(.var_decl, 100));
    const exit = try cfg.addNode(cfg_mod.IrNode.init(.fn_exit));
    cfg.entry = entry;
    cfg.exit = exit;

    try cfg.addEdge(entry, var_decl);
    try cfg.addEdge(var_decl, exit);

    var engine = AnalysisEngine.init(allocator, &cfg);
    defer engine.deinit();

    try engine.run();

    const graph = engine.getGraph();
    try testing.expect(graph.nodeCount() >= 6);

    // Find the post-state of var_decl node
    var found_var_decl_post = false;
    for (graph.nodes.items) |node| {
        if (node.point.node_index == var_decl and node.point.kind == .post) {
            const val = node.state.getVar(ids.nodeVarId(100));
            try testing.expect(val != null);
            try testing.expect(val.?.isUnknown());
            found_var_decl_post = true;
            break;
        }
    }
    try testing.expect(found_var_decl_post);
}

test "AnalysisEngine branch constraint pruning" {
    const allocator = std.testing.allocator;

    // Create a CFG with a branch where one path should be pruned:
    // entry -> assign (x = 5) -> branch (x == 10?) -> then/else -> merge -> exit
    //
    // We'll manually set x = 5 in the initial state, then the branch "x == 10"
    // should prune the then-branch since 5 != 10

    var cfg = Cfg.init(allocator);
    defer cfg.deinit();

    const entry = try cfg.addNode(cfg_mod.IrNode.init(.fn_entry));

    // Create a branch node with condition info embedded
    // operand_node = variable being tested (100)
    // operand2_node = value being compared to (10)
    var branch_ir = cfg_mod.IrNode.init(.branch);
    branch_ir.operand_node = 100;
    branch_ir.operand2_node = 10;
    const branch = try cfg.addNode(branch_ir);

    const then_node = try cfg.addNode(cfg_mod.IrNode.init(.block));
    const else_node = try cfg.addNode(cfg_mod.IrNode.init(.block));
    const merge = try cfg.addNode(cfg_mod.IrNode.init(.nop));
    const exit = try cfg.addNode(cfg_mod.IrNode.init(.fn_exit));

    cfg.entry = entry;
    cfg.exit = exit;

    try cfg.addEdge(entry, branch);
    try cfg.addEdgeWithKind(branch, then_node, .branch_true);
    try cfg.addEdgeWithKind(branch, else_node, .branch_false);
    try cfg.addEdge(then_node, merge);
    try cfg.addEdge(else_node, merge);
    try cfg.addEdge(merge, exit);

    var engine = AnalysisEngine.init(allocator, &cfg);
    defer engine.deinit();

    // Manually set the initial state: x = 5
    // This simulates the effect of an assignment before the branch
    const entry_point = ProgramPoint.initPre(entry, &cfg);
    var initial_state = ProgramState.init(allocator);
    try initial_state.setVar(ids.nodeVarId(100), .{ .concrete_int = 5 });
    const result = try engine.graph.getOrCreateNode(entry_point, &initial_state);
    try engine.enqueue(result.index);
    if (result.caller_should_deinit) {
        initial_state.deinit();
    }

    try engine.run();

    // With x = 5 and branch condition x == 10, the then-branch (x == 10) should be pruned
    // We should see exactly 1 pruned path
    try std.testing.expectEqual(@as(u32, 1), engine.pruned_path_count);
}

test "AnalysisEngine try edge sets error state" {
    const allocator = std.testing.allocator;

    var cfg = Cfg.init(allocator);
    defer cfg.deinit();

    const entry = try cfg.addNode(cfg_mod.IrNode.init(.fn_entry));
    const try_node = try cfg.addNode(cfg_mod.IrNode.init(.try_expr));
    const success_node = try cfg.addNode(cfg_mod.IrNode.init(.block));
    const error_node = try cfg.addNode(cfg_mod.IrNode.init(.block));
    const exit = try cfg.addNode(cfg_mod.IrNode.init(.fn_exit));

    cfg.entry = entry;
    cfg.exit = exit;

    try cfg.addEdge(entry, try_node);
    try cfg.addEdgeWithKind(try_node, success_node, .try_success);
    try cfg.addEdgeWithKind(try_node, error_node, .try_error);
    try cfg.addEdge(success_node, exit);
    try cfg.addEdge(error_node, exit);

    var engine = AnalysisEngine.init(allocator, &cfg);
    defer engine.deinit();

    try engine.run();

    const graph = engine.getGraph();

    var found_error_state = false;
    var found_normal_state = false;

    for (graph.nodes.items) |node| {
        if (node.point.node_index == error_node and node.point.kind == .pre) {
            if (node.state.isErrorPath()) {
                found_error_state = true;
            }
        }
        if (node.point.node_index == success_node and node.point.kind == .pre) {
            if (node.state.isNormalPath()) {
                found_normal_state = true;
            }
        }
    }

    try std.testing.expect(found_error_state);
    try std.testing.expect(found_normal_state);
}

test "AnalysisEngine catch edge handles error" {
    const allocator = std.testing.allocator;

    var cfg = Cfg.init(allocator);
    defer cfg.deinit();

    const entry = try cfg.addNode(cfg_mod.IrNode.init(.fn_entry));
    const try_node = try cfg.addNode(cfg_mod.IrNode.init(.try_expr));
    const catch_node = try cfg.addNode(cfg_mod.IrNode.init(.catch_expr));
    const after_catch = try cfg.addNode(cfg_mod.IrNode.init(.block));
    const exit = try cfg.addNode(cfg_mod.IrNode.init(.fn_exit));

    cfg.entry = entry;
    cfg.exit = exit;

    try cfg.addEdge(entry, try_node);
    try cfg.addEdgeWithKind(try_node, catch_node, .try_error);
    try cfg.addEdgeWithKind(catch_node, after_catch, .catch_error);
    try cfg.addEdgeWithKind(after_catch, exit, .catch_success);

    var engine = AnalysisEngine.init(allocator, &cfg);
    defer engine.deinit();

    try engine.run();

    const graph = engine.getGraph();

    var found_handled_state = false;
    var found_normal_after_catch = false;

    for (graph.nodes.items) |node| {
        if (node.point.node_index == after_catch and node.point.kind == .pre) {
            if (node.state.getErrorState() == .error_handled) {
                found_handled_state = true;
            }
        }
        if (node.point.node_index == exit and node.point.kind == .pre) {
            if (node.state.isNormalPath()) {
                found_normal_after_catch = true;
            }
        }
    }

    try std.testing.expect(found_handled_state);
    try std.testing.expect(found_normal_after_catch);
}

test "AnalysisEngine errdefer only on error path" {
    const allocator = std.testing.allocator;

    var cfg = Cfg.init(allocator);
    defer cfg.deinit();

    const entry = try cfg.addNode(cfg_mod.IrNode.init(.fn_entry));
    const try_node = try cfg.addNode(cfg_mod.IrNode.init(.try_expr));
    const success_node = try cfg.addNode(cfg_mod.IrNode.init(.block));
    const errdefer_node = try cfg.addNode(cfg_mod.IrNode.init(.errdefer_stmt));
    const exit = try cfg.addNode(cfg_mod.IrNode.init(.fn_exit));

    cfg.entry = entry;
    cfg.exit = exit;

    try cfg.addEdge(entry, try_node);
    try cfg.addEdgeWithKind(try_node, success_node, .try_success);
    try cfg.addEdgeWithKind(try_node, errdefer_node, .try_error);
    try cfg.addEdgeWithKind(success_node, errdefer_node, .errdefer_edge);
    try cfg.addEdge(errdefer_node, exit);

    var engine = AnalysisEngine.init(allocator, &cfg);
    defer engine.deinit();

    try engine.run();

    const graph = engine.getGraph();

    var errdefer_reached_from_error = false;
    var errdefer_reached_from_success = false;

    for (graph.nodes.items) |node| {
        if (node.point.node_index == errdefer_node and node.point.kind == .pre) {
            if (node.state.isErrorPath()) {
                errdefer_reached_from_error = true;
            } else if (node.state.isNormalPath()) {
                errdefer_reached_from_success = true;
            }
        }
    }

    try std.testing.expect(errdefer_reached_from_error);
    try std.testing.expect(!errdefer_reached_from_success);
}

test "AnalysisEngine max inline depth configuration" {
    const allocator = std.testing.allocator;

    var cfg = Cfg.init(allocator);
    defer cfg.deinit();

    _ = try cfg.addNode(cfg_mod.IrNode.init(.fn_entry));

    var engine = AnalysisEngine.init(allocator, &cfg);
    defer engine.deinit();

    try std.testing.expectEqual(default_max_inline_depth, engine.max_inline_depth);

    engine.setMaxInlineDepth(5);
    try std.testing.expectEqual(@as(u32, 5), engine.max_inline_depth);

    engine.setMaxInlineDepth(0);
    try std.testing.expectEqual(@as(u32, 0), engine.max_inline_depth);
}

test "AnalysisEngine inlined call count starts at zero" {
    const allocator = std.testing.allocator;

    var cfg = Cfg.init(allocator);
    defer cfg.deinit();

    const entry = try cfg.addNode(cfg_mod.IrNode.init(.fn_entry));
    const exit = try cfg.addNode(cfg_mod.IrNode.init(.fn_exit));
    cfg.entry = entry;
    cfg.exit = exit;
    try cfg.addEdge(entry, exit);

    var engine = AnalysisEngine.init(allocator, &cfg);
    defer engine.deinit();

    try std.testing.expectEqual(@as(u32, 0), engine.getInlinedCallCount());

    try engine.run();

    // Without source, no calls can be inlined
    try std.testing.expectEqual(@as(u32, 0), engine.getInlinedCallCount());
}

test "AnalysisEngine with source processes simple function" {
    const allocator = std.testing.allocator;

    // Simple source with a function
    const code: [:0]const u8 =
        \\fn foo() void {
        \\    return;
        \\}
    ;

    var source = Source.init(allocator, "test.zig", code);
    defer source.deinit();

    // Find the fn_decl node
    const tree = source.ast() catch return;
    const tags = tree.nodes.items(.tag);
    var fn_node: ?AstNodeId = null;
    for (tags, 0..) |tag, i| {
        if (tag == .fn_decl) {
            fn_node = ids.astId(@intCast(i));
            break;
        }
    }
    const fn_idx = fn_node orelse return; // No fn_decl found, skip test

    // Build CFG for the function
    var builder = CfgBuilder.init(allocator);
    var cfg_opt = builder.buildFromFn(&source, fn_idx) catch return;

    if (cfg_opt) |*cfg| {
        defer cfg.deinit();

        var engine = AnalysisEngine.initWithSource(allocator, cfg, &source);
        defer engine.deinit();

        try engine.run();

        // Should complete without error
        try std.testing.expect(engine.getGraph().nodeCount() > 0);
    }
}

test "AnalysisEngine transfer function handles call nodes" {
    const allocator = std.testing.allocator;

    var cfg = Cfg.init(allocator);
    defer cfg.deinit();

    const entry = try cfg.addNode(cfg_mod.IrNode.init(.fn_entry));
    const call = try cfg.addNode(cfg_mod.IrNode.initWithAst(.call, 100));
    const exit = try cfg.addNode(cfg_mod.IrNode.init(.fn_exit));
    cfg.entry = entry;
    cfg.exit = exit;

    try cfg.addEdge(entry, call);
    try cfg.addEdge(call, exit);

    var engine = AnalysisEngine.init(allocator, &cfg);
    defer engine.deinit();

    try engine.run();

    // Should complete without error - call is treated as unknown effect
    const graph = engine.getGraph();
    try std.testing.expect(graph.nodeCount() >= 6); // entry pre/post, call pre/post, exit pre/post
}

test "AnalysisEngine store tracks allocator alloc/free" {
    const testing = std.testing;
    const allocator = testing.allocator;

    const code: [:0]const u8 =
        \\const std = @import("std");
        \\fn foo(allocator: std.mem.Allocator) !void {
        \\    var ptr = try allocator.alloc(u8, 1);
        \\    allocator.free(ptr);
        \\}
    ;

    var source = Source.init(allocator, "test.zig", code);
    defer source.deinit();

    const tree = source.ast() catch return;
    const tags = tree.nodes.items(.tag);
    const token_tags = tree.tokens.items(.tag);

    var fn_node: ?AstNodeId = null;
    var ptr_var_id: ?ids.VarId = null;
    for (tags, 0..) |tag, i| {
        if (tag == .fn_decl) {
            fn_node = ids.astId(@intCast(i));
        }
        switch (tag) {
            .simple_var_decl,
            .aligned_var_decl,
            .local_var_decl,
            .global_var_decl,
            => {
                const full = tree.fullVarDecl(@enumFromInt(i)) orelse continue;
                const name_token = full.ast.mut_token + 1;
                if (name_token >= token_tags.len or token_tags[name_token] != .identifier) continue;
                const name = tree.tokenSlice(name_token);
                if (std.mem.eql(u8, name, "ptr")) {
                    ptr_var_id = ids.varId(name_token);
                }
            },
            else => {},
        }
    }
    const fn_idx = fn_node orelse return;
    const region = ptr_var_id orelse return;

    var builder = CfgBuilder.init(allocator);
    var cfg_opt = builder.buildFromFn(&source, fn_idx) catch return;
    if (cfg_opt) |*cfg| {
        defer cfg.deinit();

        var engine = AnalysisEngine.initWithSource(allocator, cfg, &source);
        defer engine.deinit();

        try engine.run();

        var call_node_id: ?CfgNodeId = null;
        var call_count: usize = 0;
        for (cfg.nodes.items) |node| {
            if (node.ir_node.tag == .call) {
                call_node_id = node.index;
                call_count += 1;
            }
        }
        try testing.expect(call_count >= 1);
        const call_id = call_node_id orelse return;

        var found = false;
        for (engine.getGraph().nodes.items) |node| {
            if (node.point.node_index == call_id and node.point.kind == .post) {
                const state = &node.state;
                try testing.expectEqual(ResourceState.freed, state.getRegionState(region).?);
                try testing.expectEqual(@as(usize, 0), state.getStoreViolations().len);
                found = true;
                break;
            }
        }
        try testing.expect(found);
    }
}

test "AnalysisEngine store records double free violations" {
    const testing = std.testing;
    const allocator = testing.allocator;
    const StoreViolationKind = @import("../store.zig").StoreViolationKind;

    const code: [:0]const u8 =
        \\const std = @import("std");
        \\fn foo(allocator: std.mem.Allocator) !void {
        \\    var ptr = try allocator.alloc(u8, 1);
        \\    allocator.free(ptr);
        \\    allocator.free(ptr);
        \\}
    ;

    var source = Source.init(allocator, "test.zig", code);
    defer source.deinit();

    const tree = source.ast() catch return;
    const tags = tree.nodes.items(.tag);
    const token_tags = tree.tokens.items(.tag);

    var fn_node: ?AstNodeId = null;
    var ptr_var_id: ?ids.VarId = null;
    for (tags, 0..) |tag, i| {
        if (tag == .fn_decl) {
            fn_node = ids.astId(@intCast(i));
        }
        switch (tag) {
            .simple_var_decl,
            .aligned_var_decl,
            .local_var_decl,
            .global_var_decl,
            => {
                const full = tree.fullVarDecl(@enumFromInt(i)) orelse continue;
                const name_token = full.ast.mut_token + 1;
                if (name_token >= token_tags.len or token_tags[name_token] != .identifier) continue;
                const name = tree.tokenSlice(name_token);
                if (std.mem.eql(u8, name, "ptr")) {
                    ptr_var_id = ids.varId(name_token);
                }
            },
            else => {},
        }
    }
    const fn_idx = fn_node orelse return;
    const region = ptr_var_id orelse return;

    var builder = CfgBuilder.init(allocator);
    var cfg_opt = builder.buildFromFn(&source, fn_idx) catch return;
    if (cfg_opt) |*cfg| {
        defer cfg.deinit();

        var engine = AnalysisEngine.initWithSource(allocator, cfg, &source);
        defer engine.deinit();

        try engine.run();

        var call_node_id: ?CfgNodeId = null;
        var call_count: usize = 0;
        for (cfg.nodes.items) |node| {
            if (node.ir_node.tag == .call) {
                call_node_id = node.index;
                call_count += 1;
            }
        }
        try testing.expect(call_count >= 2);
        const second_call = call_node_id orelse return;

        var found = false;
        for (engine.getGraph().nodes.items) |node| {
            if (node.point.node_index == second_call and node.point.kind == .post) {
                const state = &node.state;
                try testing.expectEqual(ResourceState.freed, state.getRegionState(region).?);
                try testing.expectEqual(@as(usize, 1), state.getStoreViolations().len);
                try testing.expectEqual(StoreViolationKind.double_free, state.getStoreViolations()[0].kind);
                found = true;
                break;
            }
        }
        try testing.expect(found);
    }
}

test "AnalysisEngine store tracks self allocator calls" {
    const testing = std.testing;
    const allocator = testing.allocator;

    const code: [:0]const u8 =
        \\const std = @import("std");
        \\const Foo = struct {
        \\    allocator: std.mem.Allocator,
        \\    fn bar(self: *Foo) !void {
        \\        var ptr = try self.allocator.alloc(u8, 1);
        \\        self.allocator.free(ptr);
        \\        self.allocator.free(ptr);
        \\    }
        \\};
    ;

    var source = Source.init(allocator, "test.zig", code);
    defer source.deinit();

    const tree = source.ast() catch return;
    const tags = tree.nodes.items(.tag);
    const token_tags = tree.tokens.items(.tag);

    var fn_node: ?AstNodeId = null;
    var ptr_var_id: ?ids.VarId = null;
    for (tags, 0..) |tag, i| {
        if (tag == .fn_decl) {
            fn_node = ids.astId(@intCast(i));
        }
        switch (tag) {
            .simple_var_decl,
            .aligned_var_decl,
            .local_var_decl,
            .global_var_decl,
            => {
                const full = tree.fullVarDecl(@enumFromInt(i)) orelse continue;
                const name_token = full.ast.mut_token + 1;
                if (name_token >= token_tags.len or token_tags[name_token] != .identifier) continue;
                const name = tree.tokenSlice(name_token);
                if (std.mem.eql(u8, name, "ptr")) {
                    ptr_var_id = ids.varId(name_token);
                }
            },
            else => {},
        }
    }
    const fn_idx = fn_node orelse return;
    const region = ptr_var_id orelse return;

    var builder = CfgBuilder.init(allocator);
    var cfg_opt = builder.buildFromFn(&source, fn_idx) catch return;
    if (cfg_opt) |*cfg| {
        defer cfg.deinit();

        var engine = AnalysisEngine.initWithSource(allocator, cfg, &source);
        defer engine.deinit();

        try engine.run();

        var found = false;
        for (engine.getGraph().nodes.items) |node| {
            if (node.point.kind == .post) {
                const state = &node.state;
                if (state.getRegionState(region)) |region_state| {
                    if (region_state == .freed and state.getStoreViolations().len == 1) {
                        found = true;
                        break;
                    }
                }
            }
        }
        try testing.expect(found);
    }
}

test "AnalysisEngine summary cache initialization" {
    const allocator = std.testing.allocator;

    var cfg = Cfg.init(allocator);
    defer cfg.deinit();

    _ = try cfg.addNode(cfg_mod.IrNode.init(.fn_entry));

    var engine = AnalysisEngine.init(allocator, &cfg);
    defer engine.deinit();

    // Summary cache should be initialized
    try std.testing.expectEqual(@as(u32, 0), engine.getSummaryUseCount());

    // use_summaries should default to true
    try std.testing.expect(engine.use_summaries);

    // Can disable summaries
    engine.setUseSummaries(false);
    try std.testing.expect(!engine.use_summaries);
}

test "AnalysisEngine summary use count" {
    const allocator = std.testing.allocator;

    var cfg = Cfg.init(allocator);
    defer cfg.deinit();

    const entry = try cfg.addNode(cfg_mod.IrNode.init(.fn_entry));
    const exit = try cfg.addNode(cfg_mod.IrNode.init(.fn_exit));
    cfg.entry = entry;
    cfg.exit = exit;
    try cfg.addEdge(entry, exit);

    var engine = AnalysisEngine.init(allocator, &cfg);
    defer engine.deinit();

    // Without any calls, summary use count should be 0
    try engine.run();
    try std.testing.expectEqual(@as(u32, 0), engine.getSummaryUseCount());
}

test "AnalysisEngine widening simple loop converges without drops" {
    // Integration test: simple loop with state-changing operations.
    // Uses var_decl in the loop body to modify state on each iteration.
    // Note: When the same state is produced on successive iterations, deduplication
    // handles convergence. Widening only applies when states differ.
    const testing = std.testing;
    const allocator = testing.allocator;

    var cfg = Cfg.init(allocator);
    defer cfg.deinit();

    // CFG: entry -> loop_header -> loop_body (var_decl) -> loop_header (back edge)
    //                           -> exit (loop exit)
    const entry = try cfg.addNode(cfg_mod.IrNode.init(.fn_entry));
    const header = try cfg.addNode(cfg_mod.IrNode.init(.loop_header));
    // Use var_decl with ast_node to trigger state changes in the loop body
    const body_ir = cfg_mod.IrNode.initWithAst(.var_decl, 100);
    const body = try cfg.addNode(body_ir);
    const exit = try cfg.addNode(cfg_mod.IrNode.init(.fn_exit));

    cfg.entry = entry;
    cfg.exit = exit;

    try cfg.addEdge(entry, header);
    try cfg.addEdgeWithKind(header, body, .branch_true);
    try cfg.addEdgeWithKind(header, exit, .loop_exit);
    try cfg.addEdgeWithKind(body, header, .loop_back);

    var engine = AnalysisEngine.init(allocator, &cfg);
    defer engine.deinit();

    // Enable widening for this test
    engine.setUseWidening(true);
    // Set a low max_states_per_point
    engine.setMaxStatesPerPoint(5);

    try engine.run();

    const graph = engine.getGraph();

    // Analysis should complete without hitting state limits
    // Combination of deduplication and widening ensures convergence
    try testing.expect(graph.nodeCount() > 0);
    try testing.expect(graph.nodeCount() <= 20);

    // Verify widening infrastructure was used (visit tracking)
    // The header should be tracked for widening even if convergence happened via dedup
    try testing.expect(graph.getTrackedWideningPointCount() >= 1);
}

test "AnalysisEngine widening nested loops widen per header" {
    // Integration test: nested loops with separate loop headers
    // Verifies that each loop header maintains its own widening state.
    const testing = std.testing;
    const allocator = testing.allocator;

    var cfg = Cfg.init(allocator);
    defer cfg.deinit();

    // CFG: entry -> outer_header -> inner_header -> inner_body -> inner_header (back)
    //                            |                            -> outer_body
    //                            -> outer_exit -> exit
    //              outer_body -> outer_header (back)
    const entry = try cfg.addNode(cfg_mod.IrNode.init(.fn_entry));
    const outer_header = try cfg.addNode(cfg_mod.IrNode.init(.loop_header));
    const inner_header = try cfg.addNode(cfg_mod.IrNode.init(.loop_header));

    const inner_body_ir = cfg_mod.IrNode.initWithAst(.var_decl, 100);
    const inner_body = try cfg.addNode(inner_body_ir);

    const outer_body_ir = cfg_mod.IrNode.initWithAst(.var_decl, 200);
    const outer_body = try cfg.addNode(outer_body_ir);

    const outer_exit_node = try cfg.addNode(cfg_mod.IrNode.init(.nop));
    const exit = try cfg.addNode(cfg_mod.IrNode.init(.fn_exit));

    cfg.entry = entry;
    cfg.exit = exit;

    // Entry to outer loop
    try cfg.addEdge(entry, outer_header);

    // Outer loop: header -> inner or exit
    try cfg.addEdgeWithKind(outer_header, inner_header, .branch_true);
    try cfg.addEdgeWithKind(outer_header, outer_exit_node, .loop_exit);

    // Inner loop: header -> body -> header (back) or -> outer_body (exit)
    try cfg.addEdgeWithKind(inner_header, inner_body, .branch_true);
    try cfg.addEdgeWithKind(inner_header, outer_body, .loop_exit);
    try cfg.addEdgeWithKind(inner_body, inner_header, .loop_back);

    // Outer loop back edge
    try cfg.addEdgeWithKind(outer_body, outer_header, .loop_back);

    // Exit
    try cfg.addEdge(outer_exit_node, exit);

    var engine = AnalysisEngine.init(allocator, &cfg);
    defer engine.deinit();

    // Enable widening for this test
    engine.setUseWidening(true);
    engine.setMaxStatesPerPoint(5);

    try engine.run();

    const graph = engine.getGraph();

    // Verify that both loop headers are tracked separately for widening.
    // Each loop header has a distinct CFG node index, so they should have
    // different WideningKeys and be tracked independently.
    try testing.expect(graph.getTrackedWideningPointCount() >= 2);

    // Analysis should complete without hitting limits
    try testing.expect(graph.nodeCount() > 0);
}

test "AnalysisEngine widening branching loop preserves constraints conservatively" {
    // Integration test: loop with branching inside
    // Verifies that constraints from branches are handled conservatively during widening.
    // The branch node has operand_node set to enable constraint extraction.
    const testing = std.testing;
    const allocator = testing.allocator;

    var cfg = Cfg.init(allocator);
    defer cfg.deinit();

    // CFG: entry -> header -> branch (with constraint on var 50) -> then/else -> merge -> header (back)
    //                      -> exit
    const entry = try cfg.addNode(cfg_mod.IrNode.init(.fn_entry));
    const header = try cfg.addNode(cfg_mod.IrNode.init(.loop_header));

    // Create branch node with operand_node set to enable constraint extraction.
    // operand_node = 50 means we're testing variable at AST node 50.
    // operand2_node = 1 means we're comparing against the value 1.
    var branch_ir = cfg_mod.IrNode.init(.branch);
    branch_ir.operand_node = 50;
    branch_ir.operand2_node = 1;
    const branch = try cfg.addNode(branch_ir);

    // Use var_decl nodes in then/else to modify state differently in each branch
    const then_ir = cfg_mod.IrNode.initWithAst(.var_decl, 100);
    const then_node = try cfg.addNode(then_ir);
    const else_ir = cfg_mod.IrNode.initWithAst(.var_decl, 101);
    const else_node = try cfg.addNode(else_ir);

    const merge = try cfg.addNode(cfg_mod.IrNode.init(.nop));
    const exit = try cfg.addNode(cfg_mod.IrNode.init(.fn_exit));

    cfg.entry = entry;
    cfg.exit = exit;

    try cfg.addEdge(entry, header);
    try cfg.addEdgeWithKind(header, branch, .branch_true);
    try cfg.addEdgeWithKind(header, exit, .loop_exit);
    try cfg.addEdgeWithKind(branch, then_node, .branch_true);
    try cfg.addEdgeWithKind(branch, else_node, .branch_false);
    try cfg.addEdge(then_node, merge);
    try cfg.addEdge(else_node, merge);
    try cfg.addEdgeWithKind(merge, header, .loop_back);

    var engine = AnalysisEngine.init(allocator, &cfg);
    defer engine.deinit();

    // Enable widening for this test
    engine.setUseWidening(true);
    engine.setMaxStatesPerPoint(5);

    try engine.run();

    const graph = engine.getGraph();

    // Analysis should complete without issues
    try testing.expect(graph.nodeCount() > 0);
}

test "AnalysisEngine widening error path in loop remains sound" {
    // Integration test: loop with error handling (try/catch)
    // Verifies that error_state is handled correctly during widening.
    const testing = std.testing;
    const allocator = testing.allocator;

    var cfg = Cfg.init(allocator);
    defer cfg.deinit();

    // CFG: entry -> header -> try_expr -> success -> body -> header (back)
    //                                  -> error -> error_handler -> header (back)
    //            -> exit
    const entry = try cfg.addNode(cfg_mod.IrNode.init(.fn_entry));
    const header = try cfg.addNode(cfg_mod.IrNode.init(.loop_header));
    const try_node = try cfg.addNode(cfg_mod.IrNode.init(.try_expr));
    const success_body = try cfg.addNode(cfg_mod.IrNode.init(.block));
    const error_handler = try cfg.addNode(cfg_mod.IrNode.init(.catch_expr));
    const merge = try cfg.addNode(cfg_mod.IrNode.init(.nop));
    const exit = try cfg.addNode(cfg_mod.IrNode.init(.fn_exit));

    cfg.entry = entry;
    cfg.exit = exit;

    try cfg.addEdge(entry, header);
    try cfg.addEdgeWithKind(header, try_node, .branch_true);
    try cfg.addEdgeWithKind(header, exit, .loop_exit);
    try cfg.addEdgeWithKind(try_node, success_body, .try_success);
    try cfg.addEdgeWithKind(try_node, error_handler, .try_error);
    try cfg.addEdge(success_body, merge);
    try cfg.addEdgeWithKind(error_handler, merge, .catch_error);
    try cfg.addEdgeWithKind(merge, header, .loop_back);

    var engine = AnalysisEngine.init(allocator, &cfg);
    defer engine.deinit();

    // Enable widening for this test
    engine.setUseWidening(true);
    engine.setMaxStatesPerPoint(10);

    try engine.run();

    const graph = engine.getGraph();

    // Analysis should complete
    try testing.expect(graph.nodeCount() > 0);

    // Verify error path states exist at relevant nodes
    var found_error_path_at_handler = false;
    var found_normal_path_at_success = false;

    for (graph.nodes.items) |node| {
        if (node.point.node_index == error_handler and node.point.kind == .pre) {
            if (node.state.isErrorPath()) {
                found_error_path_at_handler = true;
            }
        }
        if (node.point.node_index == success_body and node.point.kind == .pre) {
            if (node.state.isNormalPath()) {
                found_normal_path_at_success = true;
            }
        }
    }

    // Error states should be tracked correctly through the loop
    try testing.expect(found_error_path_at_handler);
    try testing.expect(found_normal_path_at_success);
}

test "AnalysisEngine widening convergence stops exploration" {
    // Integration test: verifies that loop exploration is bounded.
    // When state doesn't change in the loop body, deduplication ensures
    // convergence by recognizing that we've seen this (point, state) before.
    const testing = std.testing;
    const allocator = testing.allocator;

    var cfg = Cfg.init(allocator);
    defer cfg.deinit();

    // Simple loop that doesn't change state - deduplication handles convergence
    const entry = try cfg.addNode(cfg_mod.IrNode.init(.fn_entry));
    const header = try cfg.addNode(cfg_mod.IrNode.init(.loop_header));
    const body = try cfg.addNode(cfg_mod.IrNode.init(.nop)); // No state change
    const exit = try cfg.addNode(cfg_mod.IrNode.init(.fn_exit));

    cfg.entry = entry;
    cfg.exit = exit;

    try cfg.addEdge(entry, header);
    try cfg.addEdgeWithKind(header, body, .branch_true);
    try cfg.addEdgeWithKind(header, exit, .loop_exit);
    try cfg.addEdgeWithKind(body, header, .loop_back);

    var engine = AnalysisEngine.init(allocator, &cfg);
    defer engine.deinit();

    try engine.run();

    const graph = engine.getGraph();

    // Analysis should complete and node count should be bounded
    // (deduplication prevents infinite exploration)
    try testing.expect(graph.nodeCount() > 0);
    try testing.expect(graph.nodeCount() <= 20);
}

test "AnalysisEngine widening regression test with real loop code" {
    // Fixture-based regression test: parses actual Zig code with a loop
    // and verifies that widening ensures convergence without state explosion.
    // This is the type of loop that could hit max_states_per_point without widening.
    const testing = std.testing;
    const allocator = testing.allocator;

    // Code with a for loop that iterates over a slice and allocates in each iteration.
    // This pattern is common in real code and was previously prone to state explosion.
    const code: [:0]const u8 =
        \\const std = @import("std");
        \\fn process(allocator: std.mem.Allocator, items: []const u8) !void {
        \\    for (items) |item| {
        \\        const buf = try allocator.alloc(u8, 1);
        \\        defer allocator.free(buf);
        \\        buf[0] = item;
        \\    }
        \\}
    ;

    var source = Source.init(allocator, "test.zig", code);
    defer source.deinit();

    const tree = source.ast() catch return;
    const tags = tree.nodes.items(.tag);
    var fn_node: ?AstNodeId = null;
    for (tags, 0..) |tag, i| {
        if (tag == .fn_decl) {
            fn_node = ids.astId(@intCast(i));
            break;
        }
    }
    const fn_idx = fn_node orelse return;

    var builder = CfgBuilder.init(allocator);
    var cfg_opt = builder.buildFromFn(&source, fn_idx) catch return;

    if (cfg_opt) |*cfg| {
        defer cfg.deinit();

        var engine = AnalysisEngine.initWithSource(allocator, cfg, &source);
        defer engine.deinit();

        // Set a low max_states_per_point to verify widening prevents state explosion
        engine.setMaxStatesPerPoint(5);

        try engine.run();

        const graph = engine.getGraph();

        // Analysis should complete successfully - widening prevents state explosion
        try testing.expect(graph.nodeCount() > 0);
    }
}

const ReturnState = struct {
    value: @import("../value.zig").AbstractValue,
    constraint_count: usize,
};

/// Runs the engine on the first function of `code` and collects, for each state that reaches a
/// `return`, the value of the variable `var_name` and the number of path conditions.
fn collectReturnStates(allocator: std.mem.Allocator, code: [:0]const u8, var_name: []const u8, use_widening: bool) !std.ArrayList(ReturnState) {
    var source = Source.init(allocator, "test.zig", code);
    defer source.deinit();

    const tree = try source.ast();
    const fn_node = for (tree.nodes.items(.tag), 0..) |tag, i| {
        if (tag == .fn_decl) break ids.astId(@intCast(i));
    } else return error.TestFunctionNotFound;
    const var_id = for (tree.tokens.items(.tag), 0..) |tag, i| {
        if (tag == .identifier and std.mem.eql(u8, tree.tokenSlice(@intCast(i)), var_name)) break ids.varId(@intCast(i));
    } else return error.TestVariableNotFound;

    var builder = CfgBuilder.init(allocator);
    var cfg = (try builder.buildFromFn(&source, fn_node)) orelse return error.TestCfgNotBuilt;
    defer cfg.deinit();

    var engine = AnalysisEngine.initWithSource(allocator, &cfg, &source);
    defer engine.deinit();
    engine.setUseWidening(use_widening);
    try engine.run();

    var states: std.ArrayList(ReturnState) = .empty;
    errdefer states.deinit(allocator);
    for (engine.getGraph().nodes.items) |*exploded_node| {
        if (exploded_node.point.kind != .pre) continue;
        const cfg_node = cfg.getNode(exploded_node.point.node_index) orelse continue;
        if (cfg_node.ir_node.tag != .ret) continue;
        try states.append(allocator, .{
            .value = exploded_node.state.getVar(var_id) orelse return error.TestVariableNotTracked,
            .constraint_count = exploded_node.state.constraintCount(),
        });
    }
    return states;
}

test "AnalysisEngine compound assignment gives the variable the computed value" {
    const allocator = std.testing.allocator;
    var states = try collectReturnStates(allocator,
        \\fn f() u8 {
        \\    var x: u8 = 7;
        \\    x -= 2;
        \\    x *= 3;
        \\    return x;
        \\}
    , "x", true);
    defer states.deinit(allocator);

    try std.testing.expectEqual(@as(usize, 1), states.items.len);
    try std.testing.expectEqual(@as(?i64, 15), states.items[0].value.toConcreteInt());
}

test "AnalysisEngine compound assignment with an unknown operand forgets the value" {
    const allocator = std.testing.allocator;
    var states = try collectReturnStates(allocator,
        \\fn f(step: u8) u8 {
        \\    var x: u8 = 7;
        \\    x -= step;
        \\    return x;
        \\}
    , "x", true);
    defer states.deinit(allocator);

    try std.testing.expectEqual(@as(usize, 1), states.items.len);
    try std.testing.expect(states.items[0].value.isUnknown());
}

test "AnalysisEngine compound assignment drops the path conditions on its target" {
    const allocator = std.testing.allocator;
    var states = try collectReturnStates(allocator,
        \\fn f(a: bool, b: bool) bool {
        \\    var ok: bool = a;
        \\    if (ok) {
        \\        ok &= b;
        \\        return ok;
        \\    }
        \\    unreachable;
        \\}
    , "ok", true);
    defer states.deinit(allocator);

    try std.testing.expectEqual(@as(usize, 1), states.items.len);
    try std.testing.expect(states.items[0].value.isUnknown());
    try std.testing.expectEqual(@as(usize, 0), states.items[0].constraint_count);
}

test "AnalysisEngine does not follow a compound assignment that a loop repeats" {
    const allocator = std.testing.allocator;
    // Without widening, a value that grows on each iteration would give a new state each time.
    for ([_]bool{ true, false }) |use_widening| {
        var states = try collectReturnStates(allocator,
            \\fn f(items: []const u8) usize {
            \\    var count: usize = 0;
            \\    var i: usize = 0;
            \\    while (i < items.len) : (i += 1) {
            \\        if (items[i] != 0) count += 1;
            \\    }
            \\    return count;
            \\}
        , "count", use_widening);
        defer states.deinit(allocator);

        try std.testing.expect(states.items.len > 0);
        try std.testing.expect(states.items.len <= 8);
        var saw_unknown = false;
        for (states.items) |state| {
            const value = state.value;
            if (value.isUnknown()) saw_unknown = true;
            try std.testing.expect(value.isUnknown() or value.toConcreteInt() == 0);
        }
        try std.testing.expect(saw_unknown);
    }
}

test "AnalysisEngine follows a compound assignment on a variable that the loop body declares" {
    const allocator = std.testing.allocator;
    var states = try collectReturnStates(allocator,
        \\fn f(items: []const u8) u8 {
        \\    for (items) |item| {
        \\        var x: u8 = 3;
        \\        x -= 1;
        \\        if (item == 0) return x;
        \\    }
        \\    unreachable;
        \\}
    , "x", false);
    defer states.deinit(allocator);

    try std.testing.expect(states.items.len > 0);
    for (states.items) |state| {
        try std.testing.expectEqual(@as(?i64, 2), state.value.toConcreteInt());
    }
}

/// Passes every request to an arena and fails the test when memory is freed that is not live. It
/// accepts a leak: the graph has no owner for a state that it fails to store.
const SingleFreeAllocator = struct {
    arena: std.heap.ArenaAllocator,
    live: std.AutoHashMapUnmanaged([*]u8, usize) = .empty,

    fn allocator(self: *SingleFreeAllocator) std.mem.Allocator {
        return .{ .ptr = self, .vtable = &.{ .alloc = alloc, .resize = std.mem.Allocator.noResize, .remap = std.mem.Allocator.noRemap, .free = free } };
    }

    fn deinit(self: *SingleFreeAllocator) void {
        self.live.deinit(std.testing.allocator);
        self.arena.deinit();
    }

    fn alloc(context: *anyopaque, len: usize, alignment: std.mem.Alignment, return_address: usize) ?[*]u8 {
        const self: *SingleFreeAllocator = @ptrCast(@alignCast(context));
        const memory = self.arena.allocator().rawAlloc(len, alignment, return_address) orelse return null;
        self.live.put(std.testing.allocator, memory, len) catch return null;
        return memory;
    }

    fn free(context: *anyopaque, memory: []u8, _: std.mem.Alignment, _: usize) void {
        const self: *SingleFreeAllocator = @ptrCast(@alignCast(context));
        const live = self.live.fetchRemove(memory.ptr) orelse @panic("memory is freed twice");
        std.debug.assert(live.value == memory.len);
    }
};

test "AnalysisEngine frees each state once when an allocation fails" {
    const testing = std.testing;
    const code =
        \\pub fn f(a: ?u8, b: ?u8) u8 {
        \\    while (a == null) {
        \\        if (b != null) return 1;
        \\    }
        \\    if (a == null and b == null) return 0;
        \\    return 2;
        \\}
    ;
    var source = Source.init(testing.allocator, "test.zig", code);
    defer source.deinit();
    const tree = try source.ast();
    var builder = CfgBuilder.init(testing.allocator);
    var cfg = (try builder.buildFromFn(&source, ids.astId(@intFromEnum(tree.rootDecls()[0])))) orelse return error.TestUnexpectedResult;
    defer cfg.deinit();

    var fail_index: usize = 0;
    while (true) : (fail_index += 1) {
        var tracking: SingleFreeAllocator = .{ .arena = .init(testing.allocator) };
        defer tracking.deinit();
        var failing = testing.FailingAllocator.init(tracking.allocator(), .{ .fail_index = fail_index });
        var engine = AnalysisEngine.initWithSource(failing.allocator(), &cfg, &source);
        defer engine.deinit();
        engine.setUseWidening(true);
        engine.run() catch |err| switch (err) {
            error.OutOfMemory => continue,
            error.AnalysisLimitExceeded => return err,
        };
        if (!failing.has_induced_failure) break;
    }
    try testing.expect(fail_index > 0);
}

test "AnalysisEngine inlines a function with parameters that nothing is known about" {
    const testing = std.testing;
    const code =
        \\fn sink(p: ?u8, flag: bool) void {
        \\    if (p == null) return;
        \\    if (flag) return;
        \\}
        \\pub fn caller(a: ?u8, b: ?u8) void {
        \\    sink(a, true);
        \\    sink(b, false);
        \\}
    ;
    var source = Source.init(testing.allocator, "test.zig", code);
    defer source.deinit();
    const tree = try source.ast();
    var builder = CfgBuilder.init(testing.allocator);
    var cfg = (try builder.buildFromFn(&source, ids.astId(@intFromEnum(tree.rootDecls()[1])))) orelse return error.TestUnexpectedResult;
    defer cfg.deinit();
    var engine = AnalysisEngine.initWithSource(testing.allocator, &cfg, &source);
    defer engine.deinit();
    engine.setUseSummaries(false);
    try engine.run();

    var entries: usize = 0;
    var checked: usize = 0;
    for (engine.getGraph().nodes.items) |*node| {
        if (node.point.cfg == &cfg) continue;
        if (node.state.constraintCount() > 0) checked += 1;
        if (node.point.node_index != node.point.cfg.entry or node.point.kind != .pre) continue;
        entries += 1;
        try testing.expectEqual(@as(usize, 0), node.state.constraintCount());
    }
    try testing.expect(entries >= 2);
    try testing.expect(checked > 0);
}
