// zwanzig-disable: unused-decl
const Timer = struct {
    fn stop(_: *Timer) void {}
};

const Loop = struct { timer: ?*Timer = null };

// It is not known whether the returned value is an error, so the `errdefer` may run.
pub fn field(self: *Loop, runner: anytype) !void {
    if (self.timer) |timer| {
        errdefer self.timer.?.stop();
        return runner.run(timer);
    }
}

pub fn leftWithoutValue(timer: ?*Timer, runner: anytype) !void {
    const known = timer orelse return;
    errdefer timer.?.stop();
    return runner.run(known);
}

// No error follows, so the `errdefer` never runs.
pub fn neverRuns(timer: ?*Timer) !u8 {
    errdefer timer.?.stop();
    return 0;
}

pub fn unchecked(timer: ?*Timer, runner: anytype) !void {
    errdefer timer.?.stop();
    return runner.run();
}

// EXPECT: line=29 rule=optional-unwrap message=forced optional unwrap
