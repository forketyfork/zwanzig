//! A pointer into a standard container that is used after a call that can have moved the elements.
//!
//! A forward dataflow over the CFG follows which variable points into which container, and whether
//! the container can have moved its elements since. `events.zig` reads the syntax tree and says
//! what each node of the graph does; this file only propagates.

const std = @import("std");
const checker_mod = @import("../checker.zig");
const Checker = checker_mod.Checker;
const CheckerError = checker_mod.CheckerError;
const Diagnostic = checker_mod.Diagnostic;
const Source = @import("../source.zig").Source;
const ast_walk = @import("../ast_walk.zig");
const graph = @import("../cfg/graph.zig");
const ids = @import("../ids.zig");
const engine_scan = @import("engine_scan.zig");
const events_mod = @import("invalidated_pointer/events.zig");

const Allocator = std.mem.Allocator;
const Cfg = graph.Cfg;
const CfgEdge = graph.CfgEdge;
const Events = events_mod.Events;
const Variable = events_mod.Variable;
const ContainerId = events_mod.ContainerId;

pub const InvalidatedPointerChecker = struct {
    pub const checker: Checker = .{
        .name = "invalidated-pointer",
        .default_severity = .warning,
        .checkAstFn = checkAst,
        .engine_scan = &engine_scan_hooks,
    };

    const engine_scan_hooks = engine_scan.scanOf(FileState, .typed, true, scanFunction, null);

    const FileState = struct {
        allocator: Allocator,
        /// Made for the first function that needs it.
        parent_map: []u32 = &.{},

        pub fn init(allocator: Allocator) FileState {
            return .{ .allocator = allocator };
        }

        pub fn deinit(self: *FileState) void {
            self.allocator.free(self.parent_map);
        }
    };

    fn checkAst(
        src: *Source,
        allocator: Allocator,
        diagnostics: *std.ArrayList(Diagnostic),
        context: checker_mod.CheckerContext,
    ) CheckerError!void {
        try engine_scan.runScans(src, allocator, diagnostics, context, &.{&checker});
    }

    fn scanFunction(
        state: *FileState,
        src: *Source,
        allocator: Allocator,
        diagnostics: *std.ArrayList(Diagnostic),
        _: checker_mod.CheckerContext,
        fn_node: ids.AstNodeId,
        run: engine_scan.Run,
    ) CheckerError!void {
        const tree = src.ast() catch return;
        const file = try src.semantics();
        if (state.parent_map.len == 0) state.parent_map = try ast_walk.buildParentMap(state.allocator, tree);

        var arena_state = std.heap.ArenaAllocator.init(allocator);
        defer arena_state.deinit();
        const arena = arena_state.allocator();

        const events = (try events_mod.collect(arena, file, run.cfg, state.parent_map, ids.astIndex(fn_node))) orelse return;
        var flow: Flow = .{ .arena = arena, .cfg = run.cfg, .events = &events, .before = try arena.alloc(?PointerState, run.cfg.nodeCount()) };
        try flow.run();
        try flow.report(src, allocator, diagnostics, state.parent_map);
    }
};

const Pair = struct { variable: Variable, container: ContainerId };

/// On which paths the pointer is valid. Both can hold after a join.
const Level = struct {
    valid: bool,
    stale: bool,
    /// The call that can have moved the elements, when `stale`.
    growth: u32 = no_growth,

    const no_growth = std.math.maxInt(u32);
};

const PointerState = std.AutoHashMapUnmanaged(Pair, Level);

const Flow = struct {
    arena: Allocator,
    cfg: *const Cfg,
    events: *const Events,
    /// The state before each node; null for a node that control has not reached.
    before: []?PointerState,

    fn run(self: *Flow) Allocator.Error!void {
        @memset(self.before, null);
        self.before[ids.cfgIndex(self.cfg.entry)] = .empty;
        // A state only grows, and there are finitely many pairs, so this ends.
        var changed = true;
        while (changed) {
            changed = false;
            for (self.cfg.edges.items) |edge| {
                const from = self.before[ids.cfgIndex(edge.from)] orelse continue;
                const state = try self.along(edge, from);
                if (try self.joinInto(&self.before[ids.cfgIndex(edge.to)], state)) changed = true;
            }
        }
    }

    /// The state at the end of `edge` when `before` holds at its start.
    fn along(self: *Flow, edge: CfgEdge, before: PointerState) Allocator.Error!PointerState {
        var state = try before.clone(self.arena);
        const node = self.events.at(edge.from);
        const is_error_edge = edge.kind == .try_error or edge.kind == .catch_error;
        for (node.unknown) |container| self.forget(&state, container);
        for (node.growths) |growth| {
            // Growth that fails leaves the elements where they are.
            if (is_error_edge and growth.fails_on_error_edge) continue;
            var entries = state.iterator();
            while (entries.next()) |entry| {
                if (entry.key_ptr.container != growth.container or !entry.value_ptr.valid) continue;
                entry.value_ptr.* = .{ .valid = false, .stale = true, .growth = @min(growth.call, entry.value_ptr.growth) };
            }
        }
        for (node.bindings) |binding| {
            const applies = switch (binding.when) {
                .always => !is_error_edge,
                .on_true => edge.kind == .branch_true,
            };
            if (applies) try self.bind(&state, binding);
        }
        // The slice of a `for` is read once, when control comes to the loop from outside.
        if (edge.kind != .loop_back) {
            for (self.events.at(edge.to).loop_slices) |binding| try self.bind(&state, binding);
        }
        return state;
    }

    fn bind(self: *Flow, state: *PointerState, binding: events_mod.Binding) Allocator.Error!void {
        var values: std.ArrayList(struct { ContainerId, Level }) = .empty;
        for (binding.sources) |source| switch (source) {
            .container => |container| try values.append(self.arena, .{ container, .{ .valid = true, .stale = false } }),
            .variable, .read_through => |variable| {
                var entries = state.iterator();
                while (entries.next()) |entry| {
                    if (entry.key_ptr.variable != variable) continue;
                    const level = entry.value_ptr.*;
                    if (source == .variable) {
                        try values.append(self.arena, .{ entry.key_ptr.container, level });
                    } else if (level.valid) {
                        try values.append(self.arena, .{ entry.key_ptr.container, .{ .valid = true, .stale = false } });
                    }
                }
            },
        };
        for (self.events.containers) |container| _ = state.remove(.{ .variable = binding.variable, .container = container.id });
        for (values.items) |value| {
            const container, const level = value;
            const slot = try state.getOrPut(self.arena, .{ .variable = binding.variable, .container = container });
            slot.value_ptr.* = if (slot.found_existing) joined(slot.value_ptr.*, level) else level;
        }
    }

    /// Something may do anything to the containers that lie in `place`.
    fn forget(self: *Flow, state: *PointerState, place: ContainerId) void {
        for (self.events.containers) |container| {
            if (std.mem.indexOfScalar(ContainerId, container.places, place) == null) continue;
            for (self.events.variables) |variable| _ = state.remove(.{ .variable = variable, .container = container.id });
        }
    }

    fn joinInto(self: *Flow, target: *?PointerState, state: PointerState) Allocator.Error!bool {
        const current = if (target.*) |*existing| existing else {
            target.* = state;
            return true;
        };
        var changed = false;
        var incoming = state.iterator();
        while (incoming.next()) |entry| {
            const slot = try current.getOrPut(self.arena, entry.key_ptr.*);
            // On the other paths the variable points elsewhere, which counts as valid.
            const old: Level = if (slot.found_existing) slot.value_ptr.* else .{ .valid = true, .stale = false };
            slot.value_ptr.* = joined(old, entry.value_ptr.*);
            if (!slot.found_existing or !std.meta.eql(old, slot.value_ptr.*)) changed = true;
        }
        var existing = current.iterator();
        while (existing.next()) |entry| {
            if (entry.value_ptr.valid or state.contains(entry.key_ptr.*)) continue;
            entry.value_ptr.valid = true;
            changed = true;
        }
        return changed;
    }

    fn joined(a: Level, b: Level) Level {
        return .{ .valid = a.valid or b.valid, .stale = a.stale or b.stale, .growth = @min(a.growth, b.growth) };
    }

    // Reports, from the states after the last change.

    const Finding = struct { variable: Variable, growth: u32 };

    fn report(self: *Flow, src: *Source, allocator: Allocator, diagnostics: *std.ArrayList(Diagnostic), parent_map: []const u32) CheckerError!void {
        var reported: std.AutoHashMapUnmanaged(Finding, void) = .empty;
        var reporter: Reporter = .{ .src = src, .allocator = allocator, .diagnostics = diagnostics, .events = self.events };
        for (self.cfg.nodes.items) |node| {
            const before = self.before[ids.cfgIndex(node.index)] orelse continue;
            for (self.events.at(node.index).uses) |use| {
                try self.reportUse(&reporter, &reported, before, use);
            }
            for (self.events.at(node.index).own_slices) |own| try reporter.ownSlice(own);
        }
        for (self.cfg.edges.items) |edge| {
            const before = self.before[ids.cfgIndex(edge.from)] orelse continue;
            const state = try self.along(edge, before);
            if (edge.kind == .loop_back) {
                for (self.events.at(edge.to).loop_uses) |use| try self.reportUse(&reporter, &reported, state, use);
            }
            for (self.events.deferred) |deferred| {
                if (!try deferred.runsOn(self.arena, self.cfg, src, parent_map, edge)) continue;
                try self.reportUse(&reporter, &reported, state, deferred.use);
            }
        }
    }

    fn reportUse(self: *Flow, reporter: *Reporter, reported: *std.AutoHashMapUnmanaged(Finding, void), state: PointerState, use: events_mod.Use) CheckerError!void {
        for (self.events.containers) |container| {
            const level = state.get(.{ .variable = use.variable, .container = container.id }) orelse continue;
            if (!level.stale) continue;
            const slot = try reported.getOrPut(self.arena, .{ .variable = use.variable, .growth = level.growth });
            if (slot.found_existing) continue;
            try reporter.use(use, container, level.growth, if (level.valid) .possible else .definite);
        }
    }
};

const Reporter = struct {
    src: *Source,
    allocator: Allocator,
    diagnostics: *std.ArrayList(Diagnostic),
    events: *const Events,

    fn use(self: *Reporter, used: events_mod.Use, container: events_mod.ContainerInfo, growth: u32, confidence: @FieldType(Diagnostic, "confidence")) CheckerError!void {
        const tree = try self.src.ast();
        const growth_range = try self.src.nodeRange(@enumFromInt(growth));
        const container_text = tree.getNodeSource(@enumFromInt(container.expression));
        const method = self.events.methodName(tree, growth);
        const line = growth_range.start.line;
        const message = switch (used.kind) {
            .pointer => try std.fmt.allocPrint(self.allocator, "'{s}' points into '{s}', whose elements '{s}' on line {d} can have moved", .{
                tree.getNodeSource(@enumFromInt(used.node)), container_text, method, line,
            }),
            .loop => try std.fmt.allocPrint(self.allocator, "the loop goes on over the old elements of '{s}', which '{s}' on line {d} can have moved", .{ container_text, method, line }),
        };
        defer self.allocator.free(message);
        try self.add(used.node, growth_range, message, confidence);
    }

    fn ownSlice(self: *Reporter, own: events_mod.OwnSlice) CheckerError!void {
        const tree = try self.src.ast();
        const message = try std.fmt.allocPrint(self.allocator, "'{s}' copies from its own elements, which it can have moved before the copy", .{self.events.methodName(tree, own.call)});
        defer self.allocator.free(message);
        try self.add(own.argument, try self.src.nodeRange(@enumFromInt(own.call)), message, .definite);
    }

    fn add(self: *Reporter, node: u32, related: checker_mod.SourceRange, message: []const u8, confidence: @FieldType(Diagnostic, "confidence")) CheckerError!void {
        var diagnostic = try Diagnostic.initWithRelated(
            self.allocator,
            self.src.getFilePath(),
            InvalidatedPointerChecker.checker.name,
            .warning,
            message,
            try self.src.nodeRange(@enumFromInt(node)),
            related,
        );
        diagnostic.confidence = confidence;
        try self.diagnostics.append(self.allocator, diagnostic);
    }
};
