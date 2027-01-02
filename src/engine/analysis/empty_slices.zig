//! An allocation without elements needs no release, so `if (buf.len > 0) gpa.free(buf);` leaks
//! nothing where it does nothing. The length of a part, such as `buf[0..n]`, says nothing about the
//! allocation, and a slice with a sentinel has memory also when it has no elements.

const std = @import("std");
const ast_walk = @import("../../ast_walk.zig");
const control_flow = @import("../../analysis/control_flow.zig");
const ids = @import("../../ids.zig");
const Cfg = @import("../../cfg.zig").Cfg;
const std_models = @import("../../semantic/std_models.zig");
const Constraint = @import("../constraints.zig").Constraint;
const ProgramState = @import("../state.zig").ProgramState;
const EngineError = @import("../base.zig").EngineError;

const Ast = std.zig.Ast;
const Node = Ast.Node.Index;

/// The functions whose result has no sentinel. Any other one may add it, as `dupeZ` and
/// `allocWithOptions(u8, n, null, 0)` do.
const without_sentinel: std.StaticStringMap(void) = .initComptime(.{
    .{"alloc"}, .{"alignedAlloc"}, .{"dupe"}, .{"realloc"}, .{"allocPrint"}, .{"join"}, .{"concat"},
});

/// What a check of a length is about.
pub const Measured = union(enum) {
    /// Not the length of a whole allocation, as far as the source shows.
    other,
    name: ids.VarId,
    /// `holder.field`, and the variables that the field gets its value from.
    field: struct { holder: ids.VarId, values: []const ids.VarId },
};

pub fn mixin(comptime _Engine: type) type {
    return struct {
        /// Forgets the resources that the facts show to be empty.
        pub fn forgetEmpty(self: *_Engine, state: *ProgramState, facts: []const Constraint, cfg: *const Cfg) EngineError!void {
            if (!state.store.get().hasLiveResource()) return;
            for (facts) |fact| {
                if (fact != .int_compare) continue;
                const is_zero = switch (fact.int_compare.op) {
                    .eq, .le => fact.int_compare.value == 0,
                    .lt => fact.int_compare.value == 1,
                    .ne, .gt, .ge => false,
                };
                if (!is_zero) continue;
                switch (try measuredBy(self, fact.int_compare.var_id, cfg)) {
                    .other => {},
                    .name => |name| if (state.getRegionState(name) == .allocated) try state.trackUnknown(name),
                    .field => |field| for (field.values) |value| {
                        if (state.getRegionState(value) != .allocated or !state.store.get().isOwnedBy(value, field.holder)) continue;
                        try state.trackUnknown(value);
                    },
                }
            }
        }

        fn measuredBy(self: *_Engine, length_var: ids.VarId, cfg: *const Cfg) EngineError!Measured {
            const fn_node = cfg.fn_ast_node orelse return .other;
            if (self.measured.get(length_var)) |known| return known;
            const tree = (try self.sourceTree()) orelse return .other;
            var search: Search = .{ .engine = self, .cfg = cfg, .wanted = .{ .length = length_var } };
            try ast_walk.walk(Search, tree, ids.astIndex(fn_node), &search);
            const measured = if (search.found) |base| try measure(self, tree, base, fn_node, cfg) else .other;
            try self.measured.put(self.allocator, length_var, measured);
            return measured;
        }

        fn measure(self: *_Engine, tree: *const Ast, base: Node, fn_node: ids.AstNodeId, cfg: *const Cfg) EngineError!Measured {
            switch (tree.nodeTag(base)) {
                .identifier => {
                    const name = localOf(self, tree, base) orelse return .other;
                    return if (try isWhole(self, tree, name, fn_node, cfg, max_names)) .{ .name = name } else .other;
                },
                .field_access => {
                    const holder_node, const field_token = tree.nodeData(base).node_and_token;
                    const holder = localOf(self, tree, holder_node) orelse return .other;
                    var values: Search = .{ .engine = self, .cfg = cfg, .wanted = .{ .field = tree.tokenSlice(field_token) } };
                    defer values.values.deinit(self.allocator);
                    try ast_walk.walk(Search, tree, ids.astIndex(fn_node), &values);

                    var names: std.ArrayList(ids.VarId) = .empty;
                    const arena = self.condition_arena.allocator();
                    for (values.values.items) |value| {
                        if (isEmptyValue(tree, value)) continue;
                        const name = localOf(self, tree, value) orelse return .other;
                        if (!try isWhole(self, tree, name, fn_node, cfg, max_names)) return .other;
                        try names.append(arena, name);
                    }
                    return .{ .field = .{ .holder = holder, .values = names.items } };
                },
                else => return .other,
            }
        }

        /// How many variables are followed from one to the next.
        const max_names = 4;

        /// Whether each value of the variable is a whole allocation, or nothing.
        fn isWhole(self: *_Engine, tree: *const Ast, name: ids.VarId, fn_node: ids.AstNodeId, cfg: *const Cfg, depth: u32) EngineError!bool {
            if (depth == 0) return false;
            var values: Search = .{ .engine = self, .cfg = cfg, .wanted = .{ .variable = name } };
            defer values.values.deinit(self.allocator);
            try ast_walk.walk(Search, tree, ids.astIndex(fn_node), &values);
            if (values.is_changed_in_place) return false;
            for (values.values.items) |value| {
                if (!try isWholeValue(self, tree, value, fn_node, cfg, depth - 1)) return false;
            }
            return true;
        }

        fn isWholeValue(self: *_Engine, tree: *const Ast, value: Node, fn_node: ids.AstNodeId, cfg: *const Cfg, depth: u32) EngineError!bool {
            if (isEmptyValue(tree, value)) return true;
            switch (tree.nodeTag(value)) {
                .grouped_expression => return isWholeValue(self, tree, tree.nodeData(value).node_and_token[0], fn_node, cfg, depth),
                .@"try" => return isWholeValue(self, tree, tree.nodeData(value).node, fn_node, cfg, depth),
                .@"catch" => {
                    const operand, const handler = tree.nodeData(value).node_and_node;
                    if (!isEmptyValue(tree, handler) and !control_flow.neverYieldsValue(tree, @intFromEnum(handler))) return false;
                    return isWholeValue(self, tree, operand, fn_node, cfg, depth);
                },
                .identifier => return isWhole(self, tree, localOf(self, tree, value) orelse return false, fn_node, cfg, depth),
                .call, .call_comma, .call_one, .call_one_comma => {
                    const resource = (try _Engine.resource_calls.resolveResourceCall(self, @intFromEnum(value))) orelse return false;
                    if (resource.kind != .alloc) return false;
                    const name = std_models.calledName((try _Engine.resource_calls.exprOf(self, @intFromEnum(value))) orelse return false) orelse return false;
                    return without_sentinel.has(name);
                },
                else => return false,
            }
        }

        fn isEmptyValue(tree: *const Ast, value: Node) bool {
            switch (tree.nodeTag(value)) {
                .identifier => return std.meta.stringToEnum(enum { null, undefined }, tree.tokenSlice(tree.nodeMainToken(value))) != null,
                .address_of => {
                    var buffer: [2]Node = undefined;
                    const literal = tree.nodeData(value).node;
                    if (tree.fullStructInit(&buffer, literal)) |init| return init.ast.fields.len == 0;
                    return if (tree.fullArrayInit(&buffer, literal)) |init| init.ast.elements.len == 0 else false;
                },
                else => return false,
            }
        }

        fn localOf(self: *_Engine, tree: *const Ast, node: Node) ?ids.VarId {
            if (tree.nodeTag(node) != .identifier) return null;
            const src = self.source orelse return null;
            const bindings = src.bindings() catch return null;
            const decl = bindings.decl(bindings.resolve(@intFromEnum(node)) orelse return null);
            return if (decl.kind == .local_var) ids.varId(decl.name_token) else null;
        }

        const Search = struct {
            engine: *_Engine,
            cfg: *const Cfg,
            wanted: union(enum) {
                /// The first `base.len` with the id.
                length: ids.VarId,
                /// The values that fields of the name get.
                field: []const u8,
                /// The values that the variable gets.
                variable: ids.VarId,
            },
            found: ?Node = null,
            values: std.ArrayList(Node) = .empty,
            /// The variable changes without a new value, as in `buf.len = n;`.
            is_changed_in_place: bool = false,
            stop: bool = false,

            pub fn visit(search: *Search, tree: *const Ast, index: u32, tag: Ast.Node.Tag) EngineError!void {
                const self = search.engine;
                const node: Node = @enumFromInt(index);
                switch (search.wanted) {
                    .length => |length_var| {
                        if (tag != .field_access) return;
                        const base, const name_token = tree.nodeData(node).node_and_token;
                        if (!std.mem.eql(u8, tree.tokenSlice(name_token), "len")) return;
                        if (_Engine.var_resolution.resolveVarIdFromExpr(self, index, search.cfg) != length_var) return;
                        search.found = base;
                        search.stop = true;
                    },
                    .field => |name| {
                        var buffer: [2]Node = undefined;
                        if (tree.fullStructInit(&buffer, node)) |literal| {
                            for (literal.ast.fields) |field| {
                                if (std.mem.eql(u8, tree.tokenSlice(tree.firstToken(field) - 2), name)) try search.values.append(self.allocator, field);
                            }
                        } else if (tag == .assign) {
                            const target, const value = tree.nodeData(node).node_and_node;
                            if (tree.nodeTag(target) != .field_access) return;
                            if (std.mem.eql(u8, tree.tokenSlice(tree.nodeData(target).node_and_token[1]), name)) try search.values.append(self.allocator, value);
                        }
                    },
                    .variable => |name| {
                        if (tree.fullVarDecl(node)) |variable| {
                            if (ids.varId(variable.ast.mut_token + 1) != name) return;
                            if (variable.ast.init_node.unwrap()) |value| try search.values.append(self.allocator, value);
                        } else if (tag == .assign) {
                            const target, const value = tree.nodeData(node).node_and_node;
                            if (localOf(self, tree, target) == name) return search.values.append(self.allocator, value);
                            if (tree.nodeTag(target) != .field_access) return;
                            if (localOf(self, tree, tree.nodeData(target).node_and_token[0]) == name) search.is_changed_in_place = true;
                        } else if (tag == .assign_destructure) {
                            for (tree.assignDestructure(node).ast.variables) |target| {
                                if (localOf(self, tree, target) == name) search.is_changed_in_place = true;
                            }
                        }
                    },
                }
            }
        };
    };
}
