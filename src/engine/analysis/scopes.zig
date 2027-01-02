//! Forgets the variables that the code cannot name any more. Two paths that differ only in such a
//! variable are the same for all code that follows, so the engine analyzes that code once.

const std = @import("std");
const ids = @import("../../ids.zig");
const Cfg = @import("../../cfg.zig").Cfg;
const CfgNode = @import("../../cfg.zig").CfgNode;
const ProgramState = @import("../state.zig").ProgramState;
const EngineError = @import("../base.zig").EngineError;

/// The tokens between which each local, parameter and capture of one function is visible. A field,
/// an element or a pointee is visible as long as all variables that its name needs.
pub const Visibility = struct {
    ranges: std.AutoHashMapUnmanaged(ids.VarId, Range) = .empty,
    /// The counts of the rounds of the loops, see `rounds.zig`. A count is known in its loop, and up
    /// to the last loop over the same input. It would keep the paths with and without a round apart
    /// for no use behind that.
    rounds: std.AutoHashMapUnmanaged(ids.VarId, void) = .empty,

    const Range = struct { first: u32, last: u32 };

    pub fn deinit(self: *Visibility, allocator: std.mem.Allocator) void {
        self.ranges.deinit(allocator);
        self.rounds.deinit(allocator);
    }

    fn narrow(self: *Visibility, allocator: std.mem.Allocator, var_id: ids.VarId, range: Range) !void {
        const entry = try self.ranges.getOrPutValue(allocator, var_id, range);
        entry.value_ptr.first = @max(entry.value_ptr.first, range.first);
        entry.value_ptr.last = @min(entry.value_ptr.last, range.last);
    }
};

/// Tells which variables cannot be named at a token of a function. A variable of another function,
/// such as the caller of an inlined one, does not count: the code can come back to it.
pub const Unnamed = struct {
    visibility: *const Visibility,
    /// Null behind the end of the function.
    token: ?u32,

    pub fn contains(self: Unnamed, var_id: ids.VarId) bool {
        const range = self.visibility.ranges.get(var_id) orelse return false;
        const token = self.token orelse return true;
        return token < range.first or range.last < token;
    }

    /// Whether nothing needs the relations of the variable any more, also those to other variables.
    pub fn endsRelationsOf(self: Unnamed, var_id: ids.VarId) bool {
        return self.visibility.rounds.contains(var_id) and self.contains(var_id);
    }
};

pub fn mixin(comptime _Engine: type) type {
    return struct {
        /// The code goes on at the node.
        pub fn forgetUnnamedAt(self: *_Engine, state: *ProgramState, node: *const CfgNode, current_cfg: *const Cfg) EngineError!void {
            // A merge node has no place in the source, and the next node does the work.
            const ast_node = node.ir_node.ast_node orelse return;
            if (node.ir_node.tag == .fn_entry) return;
            const tree = (try self.sourceTree()) orelse return;
            const visibility = (try visibilityIn(self, current_cfg)) orelse return;
            try state.forgetVariables(.{ .visibility = visibility, .token = tree.firstToken(@enumFromInt(ast_node)) }, (try self.flowOrder(current_cfg)).goes_on[ids.cfgIndex(node.index)]);
        }

        /// The function of `callee_cfg` has returned.
        pub fn forgetAllOf(self: *_Engine, state: *ProgramState, callee_cfg: *const Cfg) EngineError!void {
            const visibility = (try visibilityIn(self, callee_cfg)) orelse return;
            try state.forgetVariables(.{ .visibility = visibility, .token = null }, true);
        }

        pub fn visibilityIn(self: *_Engine, cfg: *const Cfg) std.mem.Allocator.Error!?*const Visibility {
            const fn_node = cfg.fn_ast_node orelse return null;
            if (self.visibility.getPtr(fn_node)) |known| return known;
            const src = self.source orelse return null;
            const tree = try src.ast();
            const bindings = try src.bindings();
            const field_vars = try _Engine.var_resolution.fieldVarsOf(self, cfg);

            var result: Visibility = .{};
            errdefer result.deinit(self.allocator);
            for (bindings.decls.items) |decl| {
                switch (decl.kind) {
                    .local_var, .param, .capture => {},
                    .container_var, .container_fn => continue,
                }
                if (bindings.enclosingFunction(decl.scope) != ids.astIndex(fn_node)) continue;
                const range: Visibility.Range = .{
                    .first = decl.name_token + 1,
                    .last = tree.lastToken(@enumFromInt(bindings.scope(decl.scope).node)),
                };
                const var_id = ids.varId(decl.name_token);
                try result.narrow(self.allocator, var_id, range);
                if (field_vars) |fields| for (fields.of(var_id)) |part| try result.narrow(self.allocator, part, range);
            }
            try addRounds(self, &result, tree, cfg);
            try self.visibility.put(self.allocator, fn_node, result);
            return self.visibility.getPtr(fn_node);
        }

        /// A loop gets a count when the source shows the length of an input, or gives it a name.
        fn addRounds(self: *_Engine, visibility: *Visibility, tree: *const std.zig.Ast, cfg: *const Cfg) std.mem.Allocator.Error!void {
            const Loops = struct { last_token: u32 = 0 };
            var loops_over: std.AutoHashMapUnmanaged(ids.VarId, Loops) = .empty;
            defer loops_over.deinit(self.allocator);
            // A loop in a `defer` has a node for each way out of the block.
            var loops: std.AutoArrayHashMapUnmanaged(u32, void) = .empty;
            defer loops.deinit(self.allocator);
            for (cfg.nodes.items) |node| {
                if (node.ir_node.tag != .loop_header) continue;
                const for_node = node.ir_node.ast_node orelse continue;
                if (tree.fullFor(@enumFromInt(for_node)) != null) try loops.put(self.allocator, for_node, {});
            }

            for (loops.keys()) |for_node| {
                const full_for = tree.fullFor(@enumFromInt(for_node)) orelse unreachable;
                for (full_for.ast.inputs) |input| switch (try _Engine.rounds.lengthOf(self, @intFromEnum(input), cfg) orelse continue) {
                    .known => {},
                    .variable => |length_var| {
                        const entry = try loops_over.getOrPutValue(self.allocator, length_var, .{});
                        entry.value_ptr.last_token = @max(entry.value_ptr.last_token, tree.lastToken(@enumFromInt(for_node)));
                    },
                };
            }
            for (loops.keys()) |for_node| {
                const full_for = tree.fullFor(@enumFromInt(for_node)) orelse unreachable;
                var last_token = tree.lastToken(@enumFromInt(for_node));
                var is_counted = false;
                for (full_for.ast.inputs) |input| switch (try _Engine.rounds.lengthOf(self, @intFromEnum(input), cfg) orelse continue) {
                    .known => is_counted = true,
                    .variable => |length_var| {
                        const same_input = loops_over.get(length_var) orelse unreachable;
                        is_counted = true;
                        last_token = @max(last_token, same_input.last_token);
                    },
                };
                if (!is_counted) continue;
                const count = _Engine.rounds.roundVar(for_node);
                try visibility.rounds.put(self.allocator, count, {});
                try visibility.ranges.put(self.allocator, count, .{ .first = tree.firstToken(@enumFromInt(for_node)), .last = last_token });
            }
        }
    };
}

const Fixture = struct {
    visibility: Visibility = .{},
    state: ProgramState,

    /// `inner` is visible between the tokens 10 and 20, and `outer` between 2 and 50.
    const outer = ids.varId(1);
    const inner = ids.varId(9);

    fn init() !Fixture {
        const allocator = std.testing.allocator;
        var fixture: Fixture = .{ .state = ProgramState.init(allocator) };
        try fixture.visibility.narrow(allocator, outer, .{ .first = 2, .last = 50 });
        try fixture.visibility.narrow(allocator, inner, .{ .first = 10, .last = 20 });
        return fixture;
    }

    fn deinit(self: *Fixture) void {
        self.visibility.deinit(std.testing.allocator);
        self.state.deinit();
    }

    fn goTo(self: *Fixture, token: u32, goes_on: bool) !void {
        try self.state.forgetVariables(.{ .visibility = &self.visibility, .token = token }, goes_on);
    }
};

test "a value ends with its variable, and a relation stays while one side has a name" {
    const testing = std.testing;
    const Constraint = @import("../constraints.zig").Constraint;
    var fixture = try Fixture.init();
    defer fixture.deinit();
    const state = &fixture.state;
    try state.setVar(Fixture.outer, .{ .concrete_int = 1 });
    try state.setVar(Fixture.inner, .{ .concrete_int = 2 });
    try state.addConstraint(Constraint.intCompare(Fixture.inner, .gt, 0));
    try state.addConstraint(Constraint.varCompare(Fixture.outer, .lt, Fixture.inner));

    try fixture.goTo(15, true);
    try testing.expectEqual(@as(usize, 2), state.envSize());
    try testing.expectEqual(@as(usize, 2), state.constraintCount());

    try fixture.goTo(30, true);
    try testing.expectEqual(null, state.getVar(Fixture.inner));
    try testing.expect(state.getVar(Fixture.outer) != null);
    try testing.expectEqual(@as(usize, 1), state.constraintCount());
}

test "a variable is not visible before its declaration, where a loop starts again" {
    var fixture = try Fixture.init();
    defer fixture.deinit();
    try fixture.state.setVar(Fixture.inner, .{ .concrete_int = 2 });
    try fixture.goTo(5, true);
    try std.testing.expectEqual(null, fixture.state.getVar(Fixture.inner));
}

test "a live resource without a name leaks, but not where the program ends" {
    const testing = std.testing;
    for ([_]bool{ true, false }) |goes_on| {
        var fixture = try Fixture.init();
        defer fixture.deinit();
        try fixture.state.trackAllocation(Fixture.inner);
        try fixture.goTo(30, goes_on);
        try testing.expectEqual(@as(usize, if (goes_on) 1 else 0), fixture.state.getStoreViolations().len);
        try testing.expectEqual(!goes_on, fixture.state.getRegionState(Fixture.inner) != null);
    }
}

test "a resource with another name or an owner does not leak" {
    const testing = std.testing;
    for ([_]bool{ true, false }) |has_alias| {
        var fixture = try Fixture.init();
        defer fixture.deinit();
        try fixture.state.trackAllocation(Fixture.inner);
        if (has_alias) {
            try fixture.state.trackAlias(Fixture.outer, Fixture.inner);
        } else {
            try fixture.state.trackOwnership(Fixture.inner, Fixture.outer, .holds);
        }
        try fixture.goTo(30, true);
        try testing.expectEqual(@as(usize, 0), fixture.state.getStoreViolations().len);
        try testing.expectEqual(.allocated, fixture.state.getRegionState(Fixture.inner).?);
    }
}

test "a released resource keeps its state under its other name" {
    const testing = std.testing;
    var fixture = try Fixture.init();
    defer fixture.deinit();
    try fixture.state.trackAllocation(Fixture.inner);
    try fixture.state.trackAlias(Fixture.outer, Fixture.inner);
    try fixture.state.trackFree(Fixture.outer, null);
    try fixture.goTo(30, true);
    try testing.expectEqual(.freed, fixture.state.getRegionState(Fixture.outer).?);
}

test "the variables of another function stay" {
    var fixture = try Fixture.init();
    defer fixture.deinit();
    const caller_var = ids.varId(70);
    try fixture.state.setVar(caller_var, .{ .concrete_int = 2 });
    try fixture.goTo(30, true);
    try std.testing.expect(fixture.state.getVar(caller_var) != null);
}
