//! What each node of the graph does with pointers into standard containers, read from the syntax
//! tree. A form that is not known here gives no event, so the checker stays silent about it.

const std = @import("std");
const ast_walk = @import("../../ast_walk.zig");
const control_flow = @import("../../analysis/control_flow.zig");
const graph = @import("../../cfg/graph.zig");
const ids = @import("../../ids.zig");
const std_models = @import("../../semantic/std_models.zig");
const type_exprs = @import("../../analysis/type_exprs.zig");
const types = @import("../../semantic/types.zig");
const AnalysisEngine = @import("../../engine.zig").AnalysisEngine;

const Allocator = std.mem.Allocator;
const Ast = std.zig.Ast;
const Cfg = graph.Cfg;
const Expr = types.Expr;
const File = types.File;
const Node = Ast.Node;
const path_ids = AnalysisEngine.var_resolution;

/// A local, a parameter or a capture, by the token of its name, or the slice that a `for` runs over.
pub const Variable = u32;
const loop_bit: u32 = 1 << 31;

/// A container by its path, such as `self.list`, with the ids that the engine gives to paths.
pub const ContainerId = ids.VarId;

pub const ContainerInfo = struct {
    id: ContainerId,
    /// The container and what holds it: `self.list` and `self`.
    places: []const ContainerId,
    /// An expression that names it, for the message.
    expression: u32,
};

/// What a variable holds. The names `ptr`, `value_ptr` or `next` mean something only for the
/// matching kind: an element of the program can have members with these names.
pub const PointerKind = enum {
    /// A pointer to an element or to a part of one.
    element,
    /// A slice of elements.
    slice,
    /// The result of `getOrPut` or `getEntry`, which holds pointers.
    entry,
    /// An iterator that gives entries.
    iterator,
    /// An iterator that gives pointers to keys or values.
    pointer_iterator,
    /// The result of `MultiArrayList.slice`.
    slices,
};

/// How a value is taken from another variable.
pub const Access = enum {
    copy,
    /// `p` in `p orelse blk: { try map.put(...); ... }`. When the container has grown on some paths
    /// only, these can be the ones on which `p` is null.
    unless_grown,
    /// What `if (p) |v|` captures, after `if (p == null) try map.put(...);`. As above.
    payload,
    /// An address in the memory that the pointer shows: `&p.field`, `&s[i]`.
    address,
    /// `s[a..b]`
    part,
    /// `s.ptr`
    ptr_field,
    /// `entry.value_ptr`
    entry_field,
    /// `it.next()`
    next,
    /// `slices.items(.name)`
    items,
    /// An element that a loop over the slice gives by pointer.
    loop_element,

    /// What the access gives for a variable that holds `kind`, or null when it gives no pointer
    /// into the container.
    pub fn of(self: Access, kind: PointerKind) ?PointerKind {
        return switch (self) {
            .copy, .unless_grown, .payload => kind,
            .address => if (kind == .element or kind == .slice) .element else null,
            .part => if (kind == .element or kind == .slice) .slice else null,
            .ptr_field => if (kind == .slice) .element else null,
            .entry_field => if (kind == .entry) .element else null,
            .next => switch (kind) {
                .iterator => .entry,
                .pointer_iterator => .element,
                .element, .slice, .entry, .slices => null,
            },
            .items => if (kind == .slices) .slice else null,
            .loop_element => if (kind == .slice or kind == .element) .element else null,
        };
    }

    /// The access reads through the pointer. When that is stale, the read itself is the finding,
    /// and the result is not judged again.
    pub fn onlyWhenValid(self: Access) bool {
        return switch (self) {
            .next, .items, .loop_element => true,
            .copy, .payload, .unless_grown, .address, .part, .ptr_field, .entry_field => false,
        };
    }
};

pub const PointerSource = union(enum) {
    /// A new pointer into the container.
    container: struct { id: ContainerId, kind: PointerKind },
    /// A pointer that comes from another variable.
    variable: struct { variable: Variable, access: Access },
    /// A value of which nothing is known, as one of the alternatives of an `if` or an `orelse`.
    elsewhere,
};

pub const Binding = struct {
    variable: Variable,
    /// The alternatives, of which the variable gets one. Empty when the variable gets a value that
    /// is not a pointer into a container.
    sources: []const PointerSource,
    when: enum { always, on_true } = .always,
    group: u32 = undefined,
};

pub const Use = struct {
    variable: Variable,
    node: u32,
    kind: enum { pointer, loop } = .pointer,
    /// For a variable of these kinds, the code reads only what is stored in the variable, as
    /// `slice.ptr` does.
    harmless_for: std.EnumSet(PointerKind) = .init(.{}),
};

/// A place that gets a new value, so that its path names another container from then on.
pub const Replacement = struct {
    place: ContainerId,
    /// The place and what holds it.
    places: []const ContainerId,
    when: @FieldType(Binding, "when") = .always,
};

pub const Growth = struct {
    container: ContainerId,
    call: u32,
    /// The edges on which the call has failed. After `return list.append(...);`, a `defer` runs on
    /// one edge for both outcomes.
    fails_on: enum { error_edge, false_edge, any_edge },

    pub fn failsAlong(self: Growth, kind: graph.EdgeKind) bool {
        return switch (self.fails_on) {
            .any_edge => false,
            .error_edge => kind == .try_error or kind == .catch_error,
            .false_edge => kind == .branch_false or kind == .loop_exit,
        };
    }
};

/// A growing call that copies from the container that it grows.
pub const OwnSlice = struct {
    call: u32,
    argument: u32,
    /// The argument has no alternative that leads elsewhere.
    is_certain: bool,
};

/// An edge on which control leaves a block, so that the `defer` statements before it run.
pub const BlockExit = struct {
    /// Index into the edges of the graph.
    edge: u32,
    first_token: Ast.TokenIndex,
    is_error: bool,
};

/// A use in the body of a `defer`, which runs when control leaves its block.
pub const DeferredUse = struct {
    use: Use,
    /// The last token of the `defer` statement.
    last_token: Ast.TokenIndex,
    only_on_error: bool,
    block: u32,
    block_exits: []const BlockExit = &.{},
    group: u32 = undefined,

    pub fn runsOn(self: *const DeferredUse, exit: BlockExit) bool {
        return exit.first_token > self.last_token and (exit.is_error or !self.only_on_error);
    }
};

/// The edges on which control leaves `block`.
fn exitsOf(arena: Allocator, tree: *const Ast, cfg: *const Cfg, next_nodes: []const []const graph.CfgNodeId, parent_map: []const u32, block: u32) error{OutOfMemory}![]const BlockExit {
    var exits: std.ArrayList(BlockExit) = .empty;
    for (cfg.edges.items, 0..) |edge, index| {
        const from = codeOf(cfg, edge.from) orelse continue;
        if (edge.kind == .errdefer_edge) continue; // The `jump` edge of the same `return` is enough.
        if (!ast_walk.isAncestor(block, from, parent_map)) continue;
        if (!try leaves(arena, cfg, next_nodes, parent_map, block, edge.to)) continue;
        // `return error.Failed;` and the error edge of a `try`
        const returns_error = switch (tree.nodeTag(@enumFromInt(from))) {
            .@"return" => if (tree.nodeData(@enumFromInt(from)).opt_node.unwrap()) |operand| tree.nodeTag(operand) == .error_value else false,
            else => false,
        };
        try exits.append(arena, .{
            .edge = @intCast(index),
            .first_token = tree.firstToken(@enumFromInt(from)),
            .is_error = edge.kind == .try_error or returns_error,
        });
    }
    return exits.items;
}

/// Whether control is out of the block at `start`. Nodes without code join paths; what follows
/// them tells where control goes.
fn leaves(arena: Allocator, cfg: *const Cfg, next_nodes: []const []const graph.CfgNodeId, parent_map: []const u32, block: u32, start: graph.CfgNodeId) error{OutOfMemory}!bool {
    var pending: std.ArrayList(graph.CfgNodeId) = .empty;
    var seen: std.AutoHashMapUnmanaged(graph.CfgNodeId, void) = .empty;
    try pending.append(arena, start);
    while (pending.pop()) |node| {
        if (node == cfg.exit) return true;
        if (codeOf(cfg, node)) |code| {
            if (!ast_walk.isAncestor(block, code, parent_map)) return true;
            continue;
        }
        if ((try seen.getOrPut(arena, node)).found_existing) continue;
        try pending.appendSlice(arena, next_nodes[ids.cfgIndex(node)]);
    }
    return false;
}

/// The code of a node. Deferred code is on the way out of its block, so it is no code of the block.
fn codeOf(cfg: *const Cfg, node: graph.CfgNodeId) ?u32 {
    const found = cfg.getNode(node) orelse return null;
    return if (found.is_deferred) null else found.ir_node.ast_node;
}

pub const NodeEvents = struct {
    /// These see the state before the node.
    uses: []const Use = &.{},
    own_slices: []const OwnSlice = &.{},
    /// Places whose address gets out, so that anything can grow the containers in them.
    unknown: []const ContainerId = &.{},
    growths: []const Growth = &.{},
    replacements: []const Replacement = &.{},
    bindings: []const Binding = &.{},
    /// Of the header of a `for`: the slices that it reads when it starts, and reads again in each
    /// round.
    loop_slices: []const Binding = &.{},
    loop_uses: []const Use = &.{},
};

pub const Events = struct {
    nodes: []const NodeEvents,
    containers: []const ContainerInfo,
    /// Variables that can get a value from each other are in one group.
    group_count: u32,
    deferred: []const DeferredUse,

    pub fn at(self: *const Events, node: graph.CfgNodeId) *const NodeEvents {
        return &self.nodes[ids.cfgIndex(node)];
    }

    pub fn containerOf(self: *const Events, id: ContainerId) *const ContainerInfo {
        for (self.containers) |*container| {
            if (container.id == id) return container;
        }
        unreachable;
    }

    /// The name of the method that `call` calls.
    pub fn methodName(_: *const Events, tree: *const Ast, call: u32) []const u8 {
        var buffer: [1]Node.Index = undefined;
        const full = tree.fullCall(&buffer, @enumFromInt(call)) orelse unreachable;
        return tree.tokenSlice(tree.lastToken(full.ast.fn_expr));
    }
};

/// The events of a function, or null when no container grows in it.
pub fn collect(arena: Allocator, file: *const File, cfg: *const Cfg, parent_map: []const u32, fn_node: u32) error{OutOfMemory}!?Events {
    const lists = try arena.alloc(NodeLists, cfg.nodeCount());
    @memset(lists, .{});
    var collector: Collector = .{
        .arena = arena,
        .file = file,
        .tree = file.tree,
        .cfg = cfg,
        .parent_map = parent_map,
        .fn_node = fn_node,
        .lists = lists,
    };
    try collector.findContainers();
    if (!collector.has_growth) return null;
    try ast_walk.walk(Collector, file.tree, fn_node, &collector);

    collector.dropUntracked();
    const group_count = try collector.formGroups();
    try collector.findExits();

    const nodes = try arena.alloc(NodeEvents, lists.len);
    for (nodes, lists) |*node, list| node.* = .{
        .uses = list.uses.items,
        .own_slices = list.own_slices.items,
        .unknown = list.unknown.items,
        .growths = list.growths.items,
        .replacements = list.replacements.items,
        .bindings = list.bindings.items,
        .loop_slices = list.loop_slices.items,
        .loop_uses = list.loop_uses.items,
    };
    return .{
        .nodes = nodes,
        .containers = collector.containers.items,
        .group_count = group_count,
        .deferred = collector.deferred.items,
    };
}

const NodeLists = struct {
    uses: std.ArrayList(Use) = .empty,
    own_slices: std.ArrayList(OwnSlice) = .empty,
    unknown: std.ArrayList(ContainerId) = .empty,
    growths: std.ArrayList(Growth) = .empty,
    replacements: std.ArrayList(Replacement) = .empty,
    bindings: std.ArrayList(Binding) = .empty,
    loop_slices: std.ArrayList(Binding) = .empty,
    loop_uses: std.ArrayList(Use) = .empty,
};

const Collector = struct {
    arena: Allocator,
    file: *const File,
    tree: *const Ast,
    cfg: *const Cfg,
    parent_map: []const u32,
    fn_node: u32,
    lists: []NodeLists,
    containers: std.ArrayList(ContainerInfo) = .empty,
    deferred: std.ArrayList(DeferredUse) = .empty,
    /// Containers whose capacity the function reserves. How much is not known, so their growth
    /// by any other method counts as covered.
    reserved: std.AutoHashMapUnmanaged(ContainerId, void) = .empty,
    has_growth: bool = false,
    /// Variables that can change through a pointer or a part at a time.
    untracked: std.AutoHashMapUnmanaged(Variable, void) = .empty,
    stop: bool = false,

    const Error = error{OutOfMemory};

    // The first pass: which containers there are.

    fn findContainers(self: *Collector) Error!void {
        var finder: ContainerFinder = .{ .collector = self };
        try ast_walk.walk(ContainerFinder, self.tree, self.fn_node, &finder);
    }

    const ContainerFinder = struct {
        collector: *Collector,
        stop: bool = false,

        pub fn visit(finder: *ContainerFinder, tree: *const Ast, node: u32, _: Node.Tag) Error!void {
            const self = finder.collector;
            var buffer: [1]Node.Index = undefined;
            if (tree.fullCall(&buffer, @enumFromInt(node))) |_| {
                if (!self.isOwn(node)) return;
                const call = self.methodCall(node) orelse return;
                if (std_models.keepsCapacity(call.method)) try self.reserved.put(self.arena, call.id, {});
                const movement = std_models.movementOf(call.model, call.method) orelse return;
                self.has_growth = true;
                if (movement == .reserves) try self.reserved.put(self.arena, call.id, {});
            } else if (tree.fullVarDecl(@enumFromInt(node))) |full| {
                // `var list: List = try .initCapacity(gpa, n);`
                const init_node = full.ast.init_node.unwrap() orelse return;
                const constructor = self.calledMethod(self.withoutTry(@intFromEnum(init_node))) orelse return;
                if (std_models.reservesAtCreation(constructor)) try self.reserved.put(self.arena, ids.varId(full.ast.mut_token + 1), {});
            } else if (tree.nodeTag(@enumFromInt(node)) == .field_access) {
                // Code that asks for the capacity knows when the container grows.
                const base, const name_token = tree.nodeData(@enumFromInt(node)).node_and_token;
                if (!std.mem.eql(u8, tree.tokenSlice(name_token), "capacity") or !self.isContainer(@intFromEnum(base))) return;
                if (self.pathOf(@intFromEnum(base))) |place| try self.reserved.put(self.arena, place, {});
            } else if (tree.nodeTag(@enumFromInt(node)) == .assign) {
                const target, const value = tree.nodeData(@enumFromInt(node)).node_and_node;
                const constructor = self.calledMethod(self.withoutTry(@intFromEnum(value))) orelse return;
                if (!std_models.reservesAtCreation(constructor)) return;
                if (self.pathOf(@intFromEnum(target))) |place| try self.reserved.put(self.arena, place, {});
            }
        }
    };

    /// Gives each binding and each deferred use the number of its group.
    fn formGroups(self: *Collector) Error!u32 {
        var groups: Groups = .{ .arena = self.arena };
        for (self.lists) |list| {
            for ([_][]const Binding{ list.bindings.items, list.loop_slices.items }) |bindings| {
                for (bindings) |binding| {
                    const variable = try groups.indexOf(binding.variable);
                    for (binding.sources) |source| switch (source) {
                        .container, .elsewhere => {},
                        .variable => |from| groups.unite(variable, try groups.indexOf(from.variable)),
                    };
                }
            }
        }

        // The groups get consecutive numbers, by the index of their first member.
        const numbers = try self.arena.alloc(u32, groups.parents.items.len);
        var count: u32 = 0;
        for (numbers, 0..) |*number, index| {
            const root = groups.rootOf(@intCast(index));
            number.* = if (root == index) count else numbers[root];
            if (root == index) count += 1;
        }
        for (self.lists) |list| {
            for ([_][]Binding{ list.bindings.items, list.loop_slices.items }) |bindings| {
                for (bindings) |*binding| binding.group = numbers[groups.indices.get(binding.variable) orelse unreachable];
            }
        }
        var kept: usize = 0;
        for (self.deferred.items) |deferred| {
            const index = groups.indices.get(deferred.use.variable) orelse continue;
            self.deferred.items[kept] = deferred;
            self.deferred.items[kept].group = numbers[index];
            kept += 1;
        }
        self.deferred.shrinkRetainingCapacity(kept);
        return count;
    }

    /// Sets of variables. The root of a set is its member with the lowest index.
    const Groups = struct {
        arena: Allocator,
        indices: std.AutoHashMapUnmanaged(Variable, u32) = .empty,
        parents: std.ArrayList(u32) = .empty,

        fn indexOf(self: *Groups, variable: Variable) Error!u32 {
            const slot = try self.indices.getOrPut(self.arena, variable);
            if (!slot.found_existing) {
                slot.value_ptr.* = @intCast(self.parents.items.len);
                try self.parents.append(self.arena, slot.value_ptr.*);
            }
            return slot.value_ptr.*;
        }

        fn rootOf(self: *Groups, index: u32) u32 {
            var current = index;
            while (self.parents.items[current] != current) {
                self.parents.items[current] = self.parents.items[self.parents.items[current]];
                current = self.parents.items[current];
            }
            return current;
        }

        fn unite(self: *Groups, a: u32, b: u32) void {
            const first = self.rootOf(a);
            const second = self.rootOf(b);
            self.parents.items[@max(first, second)] = @min(first, second);
        }
    };

    fn findExits(self: *Collector) Error!void {
        if (self.deferred.items.len == 0) return;
        const next_nodes = try self.arena.alloc(std.ArrayList(graph.CfgNodeId), self.cfg.nodeCount());
        @memset(next_nodes, .empty);
        for (self.cfg.edges.items) |edge| try next_nodes[ids.cfgIndex(edge.from)].append(self.arena, edge.to);
        const next_slices = try self.arena.alloc([]const graph.CfgNodeId, next_nodes.len);
        for (next_slices, next_nodes) |*slice, list| slice.* = list.items;

        var by_block: std.AutoHashMapUnmanaged(u32, []const BlockExit) = .empty;
        for (self.deferred.items) |*deferred| {
            const slot = try by_block.getOrPut(self.arena, deferred.block);
            if (!slot.found_existing) slot.value_ptr.* = try exitsOf(self.arena, self.tree, self.cfg, next_slices, self.parent_map, deferred.block);
            deferred.block_exits = slot.value_ptr.*;
        }
    }

    // The second pass.

    pub fn visit(self: *Collector, tree: *const Ast, node: u32, tag: Node.Tag) Error!void {
        switch (tag) {
            .identifier => try self.visitIdentifier(node),
            .call, .call_comma, .call_one, .call_one_comma => try self.visitCall(node),
            .address_of => try self.visitAddress(node),
            .simple_var_decl, .local_var_decl, .aligned_var_decl => {
                const full = tree.fullVarDecl(@enumFromInt(node)) orelse return;
                const init_node = full.ast.init_node.unwrap() orelse return;
                const name = full.ast.mut_token + 1;
                try self.bind(node, name, @intFromEnum(init_node), .always);
                // In a loop, each round has a variable of its own.
                try self.replaceName(node, name, .always);
            },
            .assign => {
                const target, const value = tree.nodeData(@enumFromInt(node)).node_and_node;
                try self.replace(node, @intFromEnum(target));
                try self.dropPartlyAssigned(@intFromEnum(target));
                const variable = self.variableOf(@intFromEnum(target)) orelse return;
                try self.assigned(node, variable);
                try self.bind(node, variable, @intFromEnum(value), .always);
            },
            .assign_destructure => {
                for (tree.assignDestructure(@enumFromInt(node)).ast.variables) |target| {
                    if (tree.fullVarDecl(target)) |full| {
                        try self.replaceName(node, full.ast.mut_token + 1, .always);
                        continue;
                    }
                    try self.replace(node, @intFromEnum(target));
                    const variable = self.variableOf(@intFromEnum(target)) orelse continue;
                    try self.assigned(node, variable);
                    const lists = self.listsOf(node) orelse continue;
                    try lists.bindings.append(self.arena, .{ .variable = variable, .sources = &.{} });
                }
            },
            .@"if", .if_simple => {
                const full = tree.fullIf(@enumFromInt(node)) orelse return;
                const payload = full.payload_token orelse return;
                try self.bind(node, self.captureName(payload), @intFromEnum(full.ast.cond_expr), .on_true);
                try self.replaceName(node, self.captureName(payload), .on_true);
            },
            .@"while", .while_simple, .while_cont => {
                const full = tree.fullWhile(@enumFromInt(node)) orelse return;
                const payload = full.payload_token orelse return;
                try self.bind(node, self.captureName(payload), @intFromEnum(full.ast.cond_expr), .on_true);
                try self.replaceName(node, self.captureName(payload), .on_true);
            },
            .@"for", .for_simple => try self.visitFor(node),
            else => {},
        }
    }

    fn bind(self: *Collector, statement: u32, variable: Variable, value: u32, when: @FieldType(Binding, "when")) Error!void {
        const lists = self.listsOf(statement) orelse return;
        const found = try self.sources(value);
        if (when == .on_true) for (found) |*source| {
            if (source.* == .variable and source.variable.access == .copy) source.variable.access = .payload;
        };
        try lists.bindings.append(self.arena, .{ .variable = variable, .sources = found, .when = when });
    }

    fn replaceName(self: *Collector, statement: u32, name: Variable, when: @FieldType(Binding, "when")) Error!void {
        const lists = self.listsOf(statement) orelse return;
        const place = ids.varId(name);
        try lists.replacements.append(self.arena, .{ .place = place, .places = try self.arena.dupe(ContainerId, &.{place}), .when = when });
    }

    fn replace(self: *Collector, statement: u32, target: u32) Error!void {
        // `list.items.len = n;` keeps the memory.
        if (std.mem.eql(u8, self.tree.tokenSlice(self.tree.lastToken(@enumFromInt(target))), "len")) return;
        const place = self.pathOf(target) orelse return;
        const lists = self.listsOf(statement) orelse return;
        try lists.replacements.append(self.arena, .{ .place = place, .places = try self.placesOf(target) });
    }

    /// The body of a `defer` is only looked at for its uses, see `DeferredUse`, so an assignment there
    /// is not followed.
    fn assigned(self: *Collector, statement: u32, variable: Variable) Error!void {
        if (self.enclosingDefer(statement) != null) try self.untracked.put(self.arena, variable, {});
    }

    /// `slice.ptr = p; slice.len = n;`
    fn dropPartlyAssigned(self: *Collector, target: u32) Error!void {
        if (self.tree.nodeTag(@enumFromInt(target)) != .field_access) return;
        const base, const name_token = self.tree.nodeData(@enumFromInt(target)).node_and_token;
        if (!std.mem.eql(u8, self.tree.tokenSlice(name_token), "ptr")) return;
        if (self.variableOf(@intFromEnum(base))) |variable| try self.untracked.put(self.arena, variable, {});
    }

    fn dropUntracked(self: *Collector) void {
        for (self.lists) |*list| {
            for (list.bindings.items) |*binding| {
                if (self.untracked.contains(binding.variable)) binding.sources = &.{};
            }
        }
    }

    fn visitFor(self: *Collector, node: u32) Error!void {
        const full = self.tree.fullFor(@enumFromInt(node)) orelse return;
        const lists = self.listsOf(node) orelse return;
        var token = full.payload_token;
        for (full.ast.inputs) |input| {
            const by_pointer = self.tree.tokenTag(token) == .asterisk;
            const name = token + @intFromBool(by_pointer);
            token = name + 2;
            try self.replaceName(node, name, .on_true);
            const found = try self.sources(@intFromEnum(input));
            if (found.len == 0) continue;
            // `for (list.items, 0..)`: each input has a slice of its own.
            const slice: Variable = loop_bit | @intFromEnum(input);
            try lists.loop_slices.append(self.arena, .{ .variable = slice, .sources = found });
            try lists.loop_uses.append(self.arena, .{ .variable = slice, .node = @intFromEnum(input), .kind = .loop });
            if (!by_pointer) continue;
            try lists.bindings.append(self.arena, .{
                .variable = name,
                .sources = try self.arena.dupe(PointerSource, &.{.{ .variable = .{ .variable = slice, .access = .loop_element } }}),
                .when = .on_true,
            });
        }
    }

    fn visitCall(self: *Collector, node: u32) Error!void {
        if (self.methodCall(node)) |call| {
            const lists = self.listsOf(node) orelse return;
            if (std_models.givesAway(call.method)) {
                try lists.replacements.append(self.arena, .{ .place = call.id, .places = try self.arena.dupe(ContainerId, &.{call.id}) });
            }
            const movement = std_models.movementOf(call.model, call.method) orelse return;
            if (movement == .moves and self.reserved.contains(call.id)) return;
            if (std_models.copiesSlice(call.method)) try self.findOwnSlice(lists, call, node);
            const fails_on = self.failingEdges(node) orelse return;
            try lists.growths.append(self.arena, .{ .container = call.id, .call = node, .fails_on = fails_on });
            return;
        }
        // Another function can grow what it gets a mutable pointer to.
        var buffer: [1]Node.Index = undefined;
        const full = self.tree.fullCall(&buffer, @enumFromInt(node)) orelse return;
        const lists = self.listsOf(node) orelse return;
        const call = self.file.expr(node);
        const callee = call.callee();
        const fn_expr = full.ast.fn_expr;
        if (self.tree.nodeTag(fn_expr) == .field_access) {
            const receiver = @intFromEnum(self.tree.nodeData(fn_expr).node_and_token[0]);
            if (self.pathOf(receiver)) |place| {
                const only_reads = if (callee) |known| known.receiver == null or isReadOnly(known.function, 0) else false;
                if (!only_reads and !self.isContainer(receiver)) try lists.unknown.append(self.arena, place);
            }
        }
        for (full.ast.params) |argument| {
            const place = self.pathOf(@intFromEnum(argument)) orelse continue;
            const declared = self.file.expr(@intFromEnum(argument)).declaredType() orelse continue;
            const pointer = declared.file.tree.fullPtrType(@enumFromInt(declared.node)) orelse continue;
            if (pointer.size == .one and pointer.const_token == null) try lists.unknown.append(self.arena, place);
        }
    }

    /// Null when the outcome is stored or goes to a function, as in `const r = list.append(gpa, x);`
    /// and `expectError(error.OutOfMemory, list.append(gpa, x))`. Which code runs after a failure
    /// is then not known.
    fn failingEdges(self: *Collector, call: u32) ?@FieldType(Growth, "fails_on") {
        var child = call;
        while (self.tree.nodeTag(@enumFromInt(self.parent_map[child])) == .grouped_expression) child = self.parent_map[child];
        const parent: Node.Index = @enumFromInt(self.parent_map[child]);
        switch (self.tree.nodeTag(parent)) {
            .@"try" => return .error_edge,
            .@"catch" => if (@intFromEnum(self.tree.nodeData(parent).node_and_node[0]) == child) return .error_edge,
            .assign, .global_var_decl, .local_var_decl, .simple_var_decl, .aligned_var_decl => return null,
            .call, .call_comma, .call_one, .call_one_comma => return null,
            else => {},
        }
        // `if (list.append(gpa, x)) |_| {} else |err| {}`
        if (self.tree.fullIf(parent)) |full| {
            if (full.error_token != null and @intFromEnum(full.ast.cond_expr) == child) return if (self.branches(call)) .false_edge else null;
        }
        if (self.tree.fullWhile(parent)) |full| {
            if (full.error_token != null and @intFromEnum(full.ast.cond_expr) == child) return if (self.branches(call)) .false_edge else null;
        }
        return .any_edge;
    }

    /// An `if` that gives a value, as in `const ok = if (list.append(gpa, x)) |_| true else |_| false;`,
    /// has no branches in the graph.
    fn branches(self: *Collector, node: u32) bool {
        const cfg_node = self.cfg.nodeOf(self.tree, self.parent_map, node) orelse return false;
        for (self.cfg.edges.items) |edge| {
            if (edge.from == cfg_node and (edge.kind == .branch_false or edge.kind == .loop_exit)) return true;
        }
        return false;
    }

    /// Whether the parameter takes its argument by value or as a pointer to `const`.
    fn isReadOnly(function: Expr, index: usize) bool {
        var buffer: [1]Node.Index = undefined;
        const proto = function.file.tree.fullFnProto(&buffer, @enumFromInt(function.node)) orelse return false;
        if (index >= proto.ast.params.len) return false;
        const param = proto.ast.params[index];
        const pointer = function.file.tree.fullPtrType(param) orelse return function.file.tree.nodeTag(param) == .identifier;
        return pointer.const_token != null;
    }

    fn findOwnSlice(self: *Collector, lists: *NodeLists, call: MethodCall, node: u32) Error!void {
        var buffer: [1]Node.Index = undefined;
        const full = self.tree.fullCall(&buffer, @enumFromInt(node)) orelse return;
        for (full.ast.params) |argument| {
            const found = try self.sources(@intFromEnum(argument));
            for (found) |source| {
                if (source != .container or source.container.id != call.id) continue;
                try lists.own_slices.append(self.arena, .{ .call = node, .argument = @intFromEnum(argument), .is_certain = found.len == 1 });
                break;
            }
        }
    }

    /// `&place` that is not the initializer of a `const`: the address gets out.
    fn visitAddress(self: *Collector, node: u32) Error!void {
        const operand = @intFromEnum(self.tree.nodeData(@enumFromInt(node)).node);
        // The variable itself can get another value through the pointer.
        if (self.variableOf(operand)) |variable| try self.untracked.put(self.arena, variable, {});
        if (self.tree.fullVarDecl(@enumFromInt(self.parent_map[node]))) |full| {
            if (self.file.isConst(full)) return;
        }
        const lists = self.listsOf(node) orelse return;
        if (self.pathOf(operand)) |place| try lists.unknown.append(self.arena, place);
    }

    fn visitIdentifier(self: *Collector, node: u32) Error!void {
        const variable = self.variableOf(node) orelse return;
        const harmless_for = self.plainField(node) orelse {
            if (!self.isUse(node)) return;
            return self.addUse(node, .{ .variable = variable, .node = node });
        };
        // `v.ptr` and `v.value_ptr` are pointers, and the code can go on to use them.
        const goes_on = self.isPointerField(node) and self.isUse(node);
        return self.addUse(node, .{ .variable = variable, .node = node, .harmless_for = if (goes_on) .init(.{}) else harmless_for });
    }

    /// For `v.ptr` and the like, the kinds of a variable for which this reads no element.
    fn plainField(self: *Collector, ident: u32) ?std.EnumSet(PointerKind) {
        const parent: Node.Index = @enumFromInt(self.parent_map[ident]);
        if (self.tree.nodeTag(parent) != .field_access) return null;
        const name = self.tree.tokenSlice(self.tree.nodeData(parent).node_and_token[1]);
        // The length of an array is a part of its type, so a pointer to one is not read either.
        if (std.mem.eql(u8, name, "len")) return .initMany(std.enums.values(PointerKind));
        if (std.mem.eql(u8, name, "ptr")) return .initOne(.slice);
        if (std.mem.eql(u8, name, "index")) return .initMany(&.{ .entry, .iterator, .pointer_iterator });
        for ([_][]const u8{ "found_existing", "key_ptr", "value_ptr" }) |field| if (std.mem.eql(u8, name, field)) return .initOne(.entry);
        return null;
    }

    fn isPointerField(self: *Collector, ident: u32) bool {
        return std.mem.endsWith(u8, self.tree.tokenSlice(self.tree.nodeData(@enumFromInt(self.parent_map[ident])).node_and_token[1]), "ptr");
    }

    fn addUse(self: *Collector, node: u32, use: Use) Error!void {
        if (self.enclosingDefer(node)) |statement| {
            if (!self.isOwn(node)) return;
            return self.deferred.append(self.arena, .{
                .use = use,
                .last_token = self.tree.lastToken(@enumFromInt(statement)),
                .block = self.parent_map[statement],
                .only_on_error = self.tree.nodeTag(@enumFromInt(statement)) == .@"errdefer",
            });
        }
        const lists = self.listsOf(node) orelse return;
        try lists.uses.append(self.arena, use);
    }

    /// Whether the code reads or writes the memory that the pointer in `ident` points to, or hands
    /// the pointer on to code that can. Copying it to a local is not a use yet.
    fn isUse(self: *Collector, ident: u32) bool {
        var child = ident;
        while (true) {
            const parent = self.parent_map[child];
            if (parent == 0) return false;
            const data = self.tree.nodeData(@enumFromInt(parent));
            switch (self.tree.nodeTag(@enumFromInt(parent))) {
                .deref, .@"return", .array_init, .array_init_comma, .array_init_dot, .array_init_dot_comma, .array_init_dot_two, .array_init_dot_two_comma => return true,
                .struct_init, .struct_init_comma, .struct_init_dot, .struct_init_dot_comma, .struct_init_dot_two, .struct_init_dot_two_comma => return true,
                .grouped_expression, .unwrap_optional, .@"try", .@"orelse", .@"catch", .slice, .slice_open, .slice_sentinel => {},
                .call, .call_comma, .call_one, .call_one_comma => {
                    // `expectEqual(old_ptr, list.items.ptr)` compares addresses.
                    return !std.mem.eql(u8, self.calledMethod(parent) orelse "", "expectEqual");
                },
                .field_access => {
                    const name = self.tree.tokenSlice(data.node_and_token[1]);
                    for ([_][]const u8{ "len", "found_existing" }) |plain| {
                        if (std.mem.eql(u8, name, plain)) return false;
                    }
                    const gives_pointer = for ([_][]const u8{ "ptr", "key_ptr", "value_ptr" }) |pointer| {
                        if (std.mem.eql(u8, name, pointer)) break true;
                    } else false;
                    if (!gives_pointer) return !self.isUnderAddress(parent);
                },
                .array_access => {
                    if (@intFromEnum(data.node_and_node[0]) != child) return false;
                    return !self.isUnderAddress(parent);
                },
                .assign => {
                    const target, const value = data.node_and_node;
                    if (@intFromEnum(value) != child) return false;
                    // `_ = p;` and a copy to a local
                    return self.tree.nodeTag(target) != .identifier;
                },
                .builtin_call, .builtin_call_comma, .builtin_call_two, .builtin_call_two_comma => {
                    const name = type_exprs.builtinCallName(self.tree, parent) orelse return false;
                    for ([_][]const u8{ "@intFromPtr", "@TypeOf", "@sizeOf" }) |harmless| {
                        if (std.mem.eql(u8, name, harmless)) return false;
                    }
                    if (!isCast(name)) return true;
                },
                else => return false,
            }
            child = parent;
        }
    }

    /// `&p.field`, `&p[i]`: only computes an address.
    fn isUnderAddress(self: *Collector, node: u32) bool {
        var child = node;
        while (true) {
            const parent = self.parent_map[child];
            switch (self.tree.nodeTag(@enumFromInt(parent))) {
                .address_of => return true,
                .field_access, .array_access, .grouped_expression => child = parent,
                else => return false,
            }
        }
    }

    // Which containers a pointer value points into.

    fn sources(self: *Collector, node: u32) Error![]PointerSource {
        var found: std.ArrayList(PointerSource) = .empty;
        try self.appendSources(node, &found);
        return found.items;
    }

    fn appendSources(self: *Collector, node: u32, out: *std.ArrayList(PointerSource)) Error!void {
        const data = self.tree.nodeData(@enumFromInt(node));
        switch (self.tree.nodeTag(@enumFromInt(node))) {
            .grouped_expression, .unwrap_optional => try self.appendSources(@intFromEnum(data.node_and_token[0]), out),
            .@"try" => try self.appendSources(@intFromEnum(data.node), out),
            .@"orelse", .@"catch" => {
                const first = out.items.len;
                try self.appendAlternative(@intFromEnum(data.node_and_node[0]), out);
                // `old orelse blk: { try map.put(...); ... }` grows the map only when `old` is null.
                for (out.items[first..]) |*source| {
                    if (source.* == .variable and source.variable.access == .copy) source.variable.access = .unless_grown;
                }
                try self.appendAlternative(@intFromEnum(data.node_and_node[1]), out);
            },
            .@"if", .if_simple => {
                const full = self.tree.fullIf(@enumFromInt(node)) orelse return;
                try self.appendAlternative(@intFromEnum(full.ast.then_expr), out);
                if (full.ast.else_expr.unwrap()) |else_expr| try self.appendAlternative(@intFromEnum(else_expr), out);
            },
            .identifier => if (self.variableOf(node)) |variable| try out.append(self.arena, .{ .variable = .{ .variable = variable, .access = .copy } }),
            .address_of => try self.appendPlace(@intFromEnum(data.node), out),
            .slice, .slice_open, .slice_sentinel => {
                const full = self.tree.fullSlice(@enumFromInt(node)) orelse return;
                try self.appendSequence(@intFromEnum(full.ast.sliced), .part, out);
            },
            .field_access => {
                const base, const name_token = data.node_and_token;
                const name = self.tree.tokenSlice(name_token);
                if (std.mem.eql(u8, name, "items")) {
                    const model = self.modelOf(@intFromEnum(base)) orelse return;
                    if (std_models.hasItemsField(model)) try self.appendContainer(@intFromEnum(base), .slice, out);
                    return;
                }
                if (std.mem.eql(u8, name, "ptr")) return self.appendAccess(@intFromEnum(base), .ptr_field, out);
                for ([_][]const u8{ "key_ptr", "value_ptr" }) |pointer| {
                    if (std.mem.eql(u8, name, pointer)) return self.appendAccess(@intFromEnum(base), .entry_field, out);
                }
            },
            .builtin_call, .builtin_call_comma, .builtin_call_two, .builtin_call_two_comma => {
                if (!isCast(type_exprs.builtinCallName(self.tree, node) orelse return)) return;
                var buffer: [2]Node.Index = undefined;
                const params = self.tree.builtinCallParams(&buffer, @enumFromInt(node)) orelse return;
                if (params.len > 0) try self.appendSources(@intFromEnum(params[params.len - 1]), out);
            },
            .call, .call_comma, .call_one, .call_one_comma => {
                var buffer: [1]Node.Index = undefined;
                const full = self.tree.fullCall(&buffer, @enumFromInt(node)) orelse return;
                if (self.tree.nodeTag(full.ast.fn_expr) != .field_access) return;
                const receiver, const name_token = self.tree.nodeData(full.ast.fn_expr).node_and_token;
                if (self.methodCall(node)) |call| {
                    const holds = std_models.resultHolds(call.model, call.method) orelse return;
                    return self.appendContainer(@intFromEnum(receiver), switch (holds) {
                        .element => .element,
                        .slice => .slice,
                        .entry => .entry,
                        .iterator => .iterator,
                        .pointer_iterator => .pointer_iterator,
                        .slices => .slices,
                    }, out);
                }
                const name = self.tree.tokenSlice(name_token);
                if (std.mem.eql(u8, name, "next")) try self.appendAccess(@intFromEnum(receiver), .next, out);
                if (std.mem.eql(u8, name, "items")) try self.appendAccess(@intFromEnum(receiver), .items, out);
            },
            else => {},
        }
    }

    fn appendAlternative(self: *Collector, node: u32, out: *std.ArrayList(PointerSource)) Error!void {
        const before = out.items.len;
        try self.appendSources(node, out);
        if (out.items.len > before) return;
        if (control_flow.neverYieldsValue(self.tree, node) or self.file.expr(node).isNoReturnCall()) return;
        try out.append(self.arena, .elsewhere);
    }

    /// What `access` takes from the pointers that `base` gives.
    fn appendAccess(self: *Collector, base: u32, access: Access, out: *std.ArrayList(PointerSource)) Error!void {
        for (try self.sources(base)) |source| switch (source) {
            .container => |container| {
                const kind = access.of(container.kind) orelse continue;
                try out.append(self.arena, .{ .container = .{ .id = container.id, .kind = kind } });
            },
            .variable => |from| {
                // Of two accesses at once, only `s[a..b].ptr` is described.
                const combined = if (from.access == .copy) access else if (from.access == .part and access == .ptr_field) Access.address else continue;
                try out.append(self.arena, .{ .variable = .{ .variable = from.variable, .access = combined } });
            },
            .elsewhere => try out.append(self.arena, .elsewhere),
        };
    }

    /// The memory of `place`, whose address is taken.
    fn appendPlace(self: *Collector, place: u32, out: *std.ArrayList(PointerSource)) Error!void {
        const data = self.tree.nodeData(@enumFromInt(place));
        switch (self.tree.nodeTag(@enumFromInt(place))) {
            .grouped_expression, .unwrap_optional => try self.appendPlace(@intFromEnum(data.node_and_token[0]), out),
            .deref => try self.appendSources(@intFromEnum(data.node), out),
            .array_access => try self.appendSequence(@intFromEnum(data.node_and_node[0]), .address, out),
            .field_access => {
                const base = @intFromEnum(data.node_and_token[0]);
                // A field of what a pointer points to, or a part of a value that lies in place.
                if (self.variableOf(base) != null) return self.appendAccess(base, .address, out);
                const base_type = self.file.expr(base).declaredType() orelse return;
                if (base_type.shape() == .pointer) try self.appendAccess(base, .address, out) else try self.appendPlace(base, out);
            },
            else => {},
        }
    }

    /// The memory of the elements of `sequence`: a slice points to them, an array holds them.
    fn appendSequence(self: *Collector, sequence: u32, access: Access, out: *std.ArrayList(PointerSource)) Error!void {
        const before = out.items.len;
        try self.appendAccess(sequence, access, out);
        if (out.items.len != before) return;
        const sequence_type = self.file.expr(sequence).declaredType() orelse return;
        if (!sequence_type.isArrayType()) return;
        try self.appendPlace(sequence, out);
        if (access == .part) for (out.items[before..]) |*source| switch (source.*) {
            .container => |*container| container.kind = .slice,
            // A slice of an array that lies in the memory of the pointer.
            .variable => |*from| from.access = .part,
            .elsewhere => {},
        };
    }

    fn appendContainer(self: *Collector, node: u32, kind: PointerKind, out: *std.ArrayList(PointerSource)) Error!void {
        const id = self.pathOf(node) orelse return;
        for (self.containers.items) |container| {
            if (container.id == id) break;
        } else try self.containers.append(self.arena, .{ .id = id, .places = try self.placesOf(node), .expression = node });
        try out.append(self.arena, .{ .container = .{ .id = id, .kind = kind } });
    }

    // Names and paths.

    const MethodCall = struct { model: *const std_models.Container, id: ContainerId, method: []const u8 };

    /// A call of a method of a standard container whose path is known.
    fn methodCall(self: *Collector, node: u32) ?MethodCall {
        var buffer: [1]Node.Index = undefined;
        const full = self.tree.fullCall(&buffer, @enumFromInt(node)) orelse return null;
        if (self.tree.nodeTag(full.ast.fn_expr) != .field_access) return null;
        const receiver, const name_token = self.tree.nodeData(full.ast.fn_expr).node_and_token;
        const model = self.modelOf(@intFromEnum(receiver)) orelse return null;
        const id = self.pathOf(@intFromEnum(receiver)) orelse return null;
        return .{ .model = model, .id = id, .method = self.tree.tokenSlice(name_token) };
    }

    fn calledMethod(self: *Collector, node: u32) ?[]const u8 {
        var buffer: [1]Node.Index = undefined;
        const full = self.tree.fullCall(&buffer, @enumFromInt(node)) orelse return null;
        return self.tree.tokenSlice(self.tree.lastToken(full.ast.fn_expr));
    }

    fn modelOf(self: *Collector, node: u32) ?*const std_models.Container {
        // The type of `const list = &self.list;` is spelled at the place only.
        if (self.tree.nodeTag(@enumFromInt(node)) == .identifier) {
            if (self.aliasedPlace(node)) |place| return std_models.containerOf(self.file.expr(place).declaredType() orelse return null);
        }
        return std_models.containerOf(self.file.expr(node).declaredType() orelse return null);
    }

    fn isContainer(self: *Collector, node: u32) bool {
        return self.modelOf(node) != null;
    }

    /// The id of a variable or of a field path. A `const` that holds the address of a place is
    /// another name of it.
    fn pathOf(self: *Collector, node: u32) ?ContainerId {
        return self.pathWithin(node, types.max_depth);
    }

    fn pathWithin(self: *Collector, node: u32, depth: u32) ?ContainerId {
        if (depth == 0) return null;
        const data = self.tree.nodeData(@enumFromInt(node));
        switch (self.tree.nodeTag(@enumFromInt(node))) {
            .identifier => {
                const variable = self.variableOf(node) orelse return null;
                return if (self.aliasedPlace(node)) |place| self.pathWithin(place, depth - 1) else ids.varId(variable);
            },
            .grouped_expression, .unwrap_optional => return self.pathWithin(@intFromEnum(data.node_and_token[0]), depth - 1),
            .deref, .address_of => return self.pathWithin(@intFromEnum(data.node), depth - 1),
            .field_access => {
                const base, const name_token = data.node_and_token;
                const base_id = self.pathWithin(@intFromEnum(base), depth - 1) orelse return null;
                return path_ids.combineFieldAccessId(base_id, path_ids.hashFieldName(self.tree.tokenSlice(name_token)));
            },
            else => return null,
        }
    }

    fn placesOf(self: *Collector, node: u32) Error![]const ContainerId {
        var places: std.ArrayList(ContainerId) = .empty;
        var current = node;
        for (0..types.max_depth) |_| {
            try places.append(self.arena, self.pathOf(current) orelse break);
            const data = self.tree.nodeData(@enumFromInt(current));
            current = switch (self.tree.nodeTag(@enumFromInt(current))) {
                .identifier => self.aliasedPlace(current) orelse break,
                .grouped_expression, .unwrap_optional, .field_access => @intFromEnum(data.node_and_token[0]),
                .deref, .address_of => @intFromEnum(data.node),
                else => break,
            };
        }
        return places.items;
    }

    /// `place` for a name that is declared as `const name = &place;`.
    fn aliasedPlace(self: *Collector, ident: u32) ?u32 {
        const full = self.file.varDeclOf(ident) orelse return null;
        if (!self.file.isConst(full)) return null;
        const init_node = full.ast.init_node.unwrap() orelse return null;
        if (self.tree.nodeTag(init_node) != .address_of) return null;
        const place = @intFromEnum(self.tree.nodeData(init_node).node);
        return if (self.pathOfPlainPlace(place)) place else null;
    }

    /// A name or a chain of fields, not an element.
    fn pathOfPlainPlace(self: *Collector, place: u32) bool {
        var current = place;
        while (true) switch (self.tree.nodeTag(@enumFromInt(current))) {
            .identifier => return true,
            .field_access, .grouped_expression => current = @intFromEnum(self.tree.nodeData(@enumFromInt(current)).node_and_token[0]),
            else => return false,
        };
    }

    fn variableOf(self: *Collector, node: u32) ?Variable {
        if (self.tree.nodeTag(@enumFromInt(node)) != .identifier) return null;
        const decl = self.file.declOf(node) orelse return null;
        return switch (decl.kind) {
            .local_var, .param, .capture, .container_var => decl.name_token,
            .container_fn => null,
        };
    }

    fn captureName(self: *Collector, payload_token: u32) Variable {
        return payload_token + @intFromBool(self.tree.tokenTag(payload_token) == .asterisk);
    }

    fn withoutTry(self: *Collector, node: u32) u32 {
        return switch (self.tree.nodeTag(@enumFromInt(node))) {
            .@"try" => @intFromEnum(self.tree.nodeData(@enumFromInt(node)).node),
            .@"catch" => @intFromEnum(self.tree.nodeData(@enumFromInt(node)).node_and_node[0]),
            else => node,
        };
    }

    // Where code runs.

    /// The lists of the graph node that runs the code, or null for the code of a `defer`, of a
    /// nested function, or for code that never runs.
    fn listsOf(self: *Collector, node: u32) ?*NodeLists {
        if (!self.isOwn(node) or self.enclosingDefer(node) != null) return null;
        const cfg_node = self.cfg.nodeOf(self.tree, self.parent_map, node) orelse return null;
        return &self.lists[ids.cfgIndex(cfg_node)];
    }

    /// Whether the function runs the code itself, and not a function that is declared in it.
    fn isOwn(self: *Collector, node: u32) bool {
        var current = node;
        while (current != 0) : (current = self.parent_map[current]) {
            if (current == self.fn_node) return true;
            switch (self.tree.nodeTag(@enumFromInt(current))) {
                .fn_decl, .test_decl => return false,
                else => {},
            }
        }
        return false;
    }

    fn enclosingDefer(self: *Collector, node: u32) ?u32 {
        var current = node;
        while (current != 0 and current != self.fn_node) : (current = self.parent_map[current]) {
            switch (self.tree.nodeTag(@enumFromInt(current))) {
                .@"defer", .@"errdefer" => return current,
                else => {},
            }
        }
        return null;
    }
};

fn isCast(name: []const u8) bool {
    for ([_][]const u8{ "@as", "@ptrCast", "@alignCast", "@constCast", "@volatileCast" }) |cast| {
        if (std.mem.eql(u8, name, cast)) return true;
    }
    return false;
}
