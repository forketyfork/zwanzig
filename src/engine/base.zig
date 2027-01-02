const std = @import("std");

pub const EngineError = std.mem.Allocator.Error || error{AnalysisLimitExceeded};

/// Default maximum inlining depth for interprocedural analysis.
/// Functions are inlined up to this depth; deeper calls are treated as unknown effects.
pub const default_max_inline_depth: u32 = 3;

/// The bounds of an engine run. The command line, the fixtures and the unit tests take the
/// defaults from here, so that the tests run the configuration that the users run.
pub const AnalysisLimits = struct {
    /// Worklist steps before the run stops with `error.AnalysisLimitExceeded`.
    max_worklist_steps: usize = 400_000,
    /// Unique states per program point. Beyond this, a new state at the point is widened into an
    /// existing node with the same calling context.
    max_states_per_point: u32 = 50,
    /// Whether the engine widens the states where a loop goes back to its start.
    use_widening: bool = true,

    /// The limits with the values that `overrides` sets. `overrides` has an optional field for
    /// each limit, as the config file and the command line do.
    pub fn withOverrides(self: AnalysisLimits, overrides: anytype) AnalysisLimits {
        var result = self;
        inline for (comptime std.meta.fieldNames(AnalysisLimits)) |name| {
            if (@field(overrides, name)) |value| @field(result, name) = value;
        }
        return result;
    }
};
