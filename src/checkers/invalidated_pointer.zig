//! A pointer into a standard container that is used after a call that can have moved the elements.
//!
//! A forward dataflow over the CFG follows which variable points into which container, and whether
//! the container can have moved its elements since. `events.zig` reads the syntax tree and says
//! what each node of the graph does; this file only propagates. Variables that never get a value
//! from each other are independent, so each group of related variables has a dataflow of its own.
//! The state of a node is small then, also in a function with thousands of pointers.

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
        var reporter: Reporter = .{ .src = src, .allocator = allocator, .diagnostics = diagnostics, .events = &events };
        for (events.nodes) |node| {
            for (node.own_slices) |own| try reporter.ownSlice(own);
        }

        var group_arena = std.heap.ArenaAllocator.init(allocator);
        defer group_arena.deinit();
        var flow: Flow = .{
            .arena = group_arena.allocator(),
            .cfg = run.cfg,
            .events = &events,
            .before = try arena.alloc(?PointerState, run.cfg.nodeCount()),
            .group = undefined,
        };
        for (0..events.group_count) |group| {
            _ = group_arena.reset(.retain_capacity);
            flow.group = @intCast(group);
            flow.scratch = .empty;
            try flow.run();
            try flow.report(&reporter);
        }
    }
};

/// On which paths the pointer is valid. Both can hold after a join.
const Level = struct {
    valid: bool,
    stale: bool,
    /// The call that can have moved the elements, when `stale`.
    growth: u32 = no_growth,

    const no_growth = std.math.maxInt(u32);
};

/// That a variable points into a container.
const Entry = struct { variable: Variable, container: ContainerId, level: Level };

/// At most one entry for a variable and a container.
const PointerState = std.ArrayList(Entry);

fn find(state: PointerState, variable: Variable, container: ContainerId) ?*Entry {
    for (state.items) |*entry| {
        if (entry.variable == variable and entry.container == container) return entry;
    }
    return null;
}

/// A group whose state would get larger than this is not judged. Only generated code has one.
const max_entries = 256;

const Flow = struct {
    arena: Allocator,
    cfg: *const Cfg,
    events: *const Events,
    /// The state before each node; null for a node that control has not reached.
    before: []?PointerState,
    /// The group of variables that is followed now.
    group: u32,
    /// The state at the end of an edge, until the next edge.
    scratch: PointerState = .empty,
    too_large: bool = false,

    fn run(self: *Flow) Allocator.Error!void {
        self.too_large = false;
        @memset(self.before, null);
        self.before[ids.cfgIndex(self.cfg.entry)] = .empty;
        // A state only grows, and there are finitely many entries, so this ends.
        var changed = true;
        while (changed and !self.too_large) {
            changed = false;
            for (self.cfg.edges.items) |edge| {
                const from = self.before[ids.cfgIndex(edge.from)] orelse continue;
                try self.along(edge, from);
                if (try self.joinInto(&self.before[ids.cfgIndex(edge.to)])) changed = true;
            }
        }
    }

    /// Puts the state at the end of `edge` into `scratch`, when `before` holds at its start.
    fn along(self: *Flow, edge: CfgEdge, before: PointerState) Allocator.Error!void {
        self.scratch.clearRetainingCapacity();
        try self.scratch.appendSlice(self.arena, before.items);
        const node = self.events.at(edge.from);
        const is_error_edge = edge.kind == .try_error or edge.kind == .catch_error;
        if (self.scratch.items.len > 0) {
            for (node.unknown) |place| self.forget(place);
            for (node.growths) |growth| {
                // Growth that fails leaves the elements where they are.
                if (is_error_edge and growth.fails_on_error_edge) continue;
                for (self.scratch.items) |*entry| {
                    if (entry.container != growth.container or !entry.level.valid) continue;
                    entry.level = .{ .valid = false, .stale = true, .growth = @min(growth.call, entry.level.growth) };
                }
            }
        }
        for (node.bindings) |binding| {
            const applies = switch (binding.when) {
                .always => !is_error_edge,
                .on_true => edge.kind == .branch_true,
            };
            if (applies) try self.bind(binding);
        }
        // The slice of a `for` is read once, when control comes to the loop from outside.
        if (edge.kind != .loop_back) {
            for (self.events.at(edge.to).loop_slices) |binding| try self.bind(binding);
        }
        if (self.scratch.items.len > max_entries) self.too_large = true;
    }

    fn bind(self: *Flow, binding: events_mod.Binding) Allocator.Error!void {
        if (binding.group != self.group) return;
        // The new values first: they can come from the variable itself.
        const old_len = self.scratch.items.len;
        for (binding.sources) |source| switch (source) {
            .container => |container| try self.addValue(old_len, binding.variable, container, .{ .valid = true, .stale = false }),
            .variable, .read_through => |variable| for (0..old_len) |index| {
                const entry = self.scratch.items[index];
                if (entry.variable != variable) continue;
                if (source == .variable) {
                    try self.addValue(old_len, binding.variable, entry.container, entry.level);
                } else if (entry.level.valid) {
                    try self.addValue(old_len, binding.variable, entry.container, .{ .valid = true, .stale = false });
                }
            },
        };
        var index: usize = 0;
        var kept: usize = 0;
        while (index < self.scratch.items.len) : (index += 1) {
            if (index < old_len and self.scratch.items[index].variable == binding.variable) continue;
            self.scratch.items[kept] = self.scratch.items[index];
            kept += 1;
        }
        self.scratch.shrinkRetainingCapacity(kept);
    }

    /// Adds to the entries from `first` on, which are the new values of `variable`.
    fn addValue(self: *Flow, first: usize, variable: Variable, container: ContainerId, level: Level) Allocator.Error!void {
        for (self.scratch.items[first..]) |*entry| {
            if (entry.container != container) continue;
            entry.level = joined(entry.level, level);
            return;
        }
        try self.scratch.append(self.arena, .{ .variable = variable, .container = container, .level = level });
    }

    /// Something may do anything to the containers that lie in `place`.
    fn forget(self: *Flow, place: ContainerId) void {
        var index: usize = 0;
        while (index < self.scratch.items.len) {
            const container = self.events.containerOf(self.scratch.items[index].container);
            if (std.mem.indexOfScalar(ContainerId, container.places, place) == null) index += 1 else _ = self.scratch.swapRemove(index);
        }
    }

    /// Joins `scratch` into the state before a node, and tells whether that changed it.
    fn joinInto(self: *Flow, target: *?PointerState) Allocator.Error!bool {
        const current = if (target.*) |*existing| existing else {
            var first: PointerState = .empty;
            try first.appendSlice(self.arena, self.scratch.items);
            target.* = first;
            return true;
        };
        var changed = false;
        for (self.scratch.items) |incoming| {
            if (find(current.*, incoming.variable, incoming.container)) |entry| {
                const level = joined(entry.level, incoming.level);
                if (std.meta.eql(level, entry.level)) continue;
                entry.level = level;
            } else {
                // On the other paths the variable points elsewhere, which counts as valid.
                var added = incoming;
                added.level.valid = true;
                try current.append(self.arena, added);
            }
            changed = true;
        }
        for (current.items) |*entry| {
            if (entry.level.valid or find(self.scratch, entry.variable, entry.container) != null) continue;
            entry.level.valid = true;
            changed = true;
        }
        return changed;
    }

    fn joined(a: Level, b: Level) Level {
        return .{ .valid = a.valid or b.valid, .stale = a.stale or b.stale, .growth = @min(a.growth, b.growth) };
    }

    // Reports, from the states after the last change.

    const Finding = struct { variable: Variable, growth: u32 };
    const Reported = std.AutoHashMapUnmanaged(Finding, void);

    fn report(self: *Flow, reporter: *Reporter) CheckerError!void {
        if (self.too_large) return;
        var reported: Reported = .empty;
        for (self.cfg.nodes.items) |node| {
            const before = self.before[ids.cfgIndex(node.index)] orelse continue;
            if (before.items.len == 0) continue;
            for (self.events.at(node.index).uses) |use| try self.reportUse(reporter, &reported, before, use);
        }
        for (self.cfg.edges.items) |edge| {
            if (edge.kind != .loop_back or self.events.at(edge.to).loop_uses.len == 0) continue;
            try self.along(edge, self.before[ids.cfgIndex(edge.from)] orelse continue);
            for (self.events.at(edge.to).loop_uses) |use| try self.reportUse(reporter, &reported, self.scratch, use);
        }
        for (self.events.deferred) |deferred| {
            if (deferred.group != self.group) continue;
            for (deferred.block_exits) |exit| {
                if (!deferred.runsOn(exit)) continue;
                const edge = self.cfg.edges.items[exit.edge];
                try self.along(edge, self.before[ids.cfgIndex(edge.from)] orelse continue);
                try self.reportUse(reporter, &reported, self.scratch, deferred.use);
            }
        }
    }

    fn reportUse(self: *Flow, reporter: *Reporter, reported: *Reported, state: PointerState, use: events_mod.Use) CheckerError!void {
        for (state.items) |entry| {
            if (entry.variable != use.variable or !entry.level.stale) continue;
            const slot = try reported.getOrPut(self.arena, .{ .variable = use.variable, .growth = entry.level.growth });
            if (slot.found_existing) continue;
            const confidence: Confidence = if (entry.level.valid) .possible else .definite;
            try reporter.use(use, self.events.containerOf(entry.container), entry.level.growth, confidence);
        }
    }
};

const Confidence = @FieldType(Diagnostic, "confidence");

const Reporter = struct {
    src: *Source,
    allocator: Allocator,
    diagnostics: *std.ArrayList(Diagnostic),
    events: *const Events,

    fn use(self: *Reporter, used: events_mod.Use, container: *const events_mod.ContainerInfo, growth: u32, confidence: Confidence) CheckerError!void {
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

    fn add(self: *Reporter, node: u32, related: checker_mod.SourceRange, message: []const u8, confidence: Confidence) CheckerError!void {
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
