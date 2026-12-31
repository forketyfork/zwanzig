//! The events of a run. A generated function calls the functions of `prelude.zig` with a number
//! that occurs once in its source, and gets a random result. The numbers of the calls, in the
//! order in which they ran, are the trace of the run.

const std = @import("std");

/// The numbers for the start of the function and for its return. The generated calls come after.
pub const start: u32 = 0;
pub const end: u32 = 1;

pub const Kind = enum { a, b, c };
pub const Failure = error{ A, B };

/// The event functions, by their names in the prelude.
pub const Function = enum {
    step,
    die,
    int,
    flag,
    kind,
    optInt,
    optFlag,
    optKind,
    optVoid,
    errInt,
    errFlag,
    errVoid,

    pub fn Result(function: Function) type {
        return switch (function) {
            .step, .die => void,
            .int => u32,
            .flag => bool,
            .kind => Kind,
            .optInt => ?u32,
            .optFlag => ?bool,
            .optKind => ?Kind,
            .optVoid => ?void,
            .errInt => Failure!u32,
            .errFlag => Failure!bool,
            .errVoid => Failure!void,
        };
    }
};

pub const Events = struct {
    trace: [budget]u32 = undefined,
    len: usize = 0,
    spent: usize = 0,
    prng: std.Random.DefaultPrng,
    /// The run has used up its budget, and must stop now. Without a budget, a loop could go on
    /// for ever.
    is_exhausted: bool = false,

    /// How many events and random numbers a run can have.
    const budget = 400;

    pub fn init(seed: u64) Events {
        return .{ .prng = .init(seed) };
    }

    pub fn recorded(self: *const Events) []const u32 {
        return self.trace[0..self.len];
    }

    pub fn call(self: *Events, comptime function: Function, number: u32) function.Result() {
        self.record(number);
        return self.random(function.Result());
    }

    pub fn record(self: *Events, number: u32) void {
        self.spend();
        if (self.is_exhausted) return;
        self.trace[self.len] = number;
        self.len += 1;
    }

    /// A random result, which is not an event of its own. Null and the errors are frequent,
    /// because they lead to other code.
    pub fn random(self: *Events, comptime T: type) T {
        return switch (@typeInfo(T)) {
            .void => {},
            .int => self.roll(4),
            .bool => self.roll(2) == 0,
            .@"enum" => @enumFromInt(self.roll(std.enums.values(T).len)),
            .optional => |optional| if (self.roll(3) == 0) null else self.random(optional.child),
            .error_union => |error_union| switch (self.roll(4)) {
                0 => error.A,
                1 => error.B,
                else => self.random(error_union.payload),
            },
            else => comptime unreachable,
        };
    }

    fn roll(self: *Events, comptime sides: u32) u32 {
        self.spend();
        return self.prng.random().uintLessThan(u32, sides);
    }

    fn spend(self: *Events) void {
        if (self.spent == budget) self.is_exhausted = true else self.spent += 1;
    }
};
