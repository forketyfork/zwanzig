//! Decides how sure a finding is, from all states of the program that get to it.

const std = @import("std");
const Cfg = @import("../cfg.zig").Cfg;
const AnalysisEngine = @import("../engine.zig").AnalysisEngine;
const ProgramState = @import("../engine/state.zig").ProgramState;

const Error = std.mem.Allocator.Error;

/// What one state says about the code in question.
pub const Outcome = enum {
    /// It goes wrong.
    wrong,
    /// It can go wrong: the state allows a value with which it does.
    can_go_wrong,
    right,
    /// The state does not know enough.
    unknown,
};

pub const Verdict = enum {
    /// It goes wrong on every path that gets there.
    definite,
    /// It goes wrong, or can, on some path.
    possible,
    /// Nothing shows that it can go wrong, or no path gets there.
    none,
};

/// `expr` is the code that can go wrong. `context` has the method
/// `outcome(state: ?*const ProgramState) !Outcome`. It gets null for code in a `defer`, which runs
/// in a state that the engine does not have.
pub fn judge(engine: *AnalysisEngine, tree: *const std.zig.Ast, parent_map: []const u32, cfg: *const Cfg, expr: u32, context: anytype) Error!Verdict {
    const node_index = cfg.nodeOf(tree, parent_map, expr) orelse return .none;
    const path = try engine.operandPath(expr, node_index, parent_map, cfg);
    if (path.is_deferred) return switch (try context.outcome(null)) {
        .wrong => .definite,
        .can_go_wrong => .possible,
        .right, .unknown => .none,
    };

    var states: usize = 0;
    var wrong: usize = 0;
    var can_go_wrong = false;
    for (engine.getGraph().nodes.items) |*exploded_node| {
        const point = exploded_node.point;
        if (point.cfg != cfg or point.kind != .pre or point.node_index != node_index) continue;
        var at_operand = try engine.statesAtOperand(&exploded_node.state, path, cfg);
        defer at_operand.deinit();
        for (at_operand.list.items) |*state| {
            states += 1;
            switch (try context.outcome(state)) {
                .wrong => wrong += 1,
                .can_go_wrong => can_go_wrong = true,
                .right, .unknown => {},
            }
        }
    }
    if (states > 0 and wrong == states) return .definite;
    return if (wrong > 0 or can_go_wrong) .possible else .none;
}
