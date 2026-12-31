//! The declarations in front of the generated functions. The graph is built from this source, and
//! `compiled_check.zig` runs it, compiled together with the functions.

const run = @import("root");

const Kind = run.Kind;
const Failure = run.Failure;

const taken = true;
const not_taken = false;

const Pair = struct {
    first: u32,
    second: u32,

    fn sum(pair: Pair) u32 {
        return pair.first +% pair.second;
    }
};

// The event functions.

fn step(number: u32) void {
    return run.event(.step, number);
}

fn die(number: u32) noreturn {
    run.event(.die, number);
    run.stop();
}

fn int(number: u32) u32 {
    return run.event(.int, number);
}

fn flag(number: u32) bool {
    return run.event(.flag, number);
}

fn kind(number: u32) Kind {
    return run.event(.kind, number);
}

fn optInt(number: u32) ?u32 {
    return run.event(.optInt, number);
}

fn optFlag(number: u32) ?bool {
    return run.event(.optFlag, number);
}

fn optKind(number: u32) ?Kind {
    return run.event(.optKind, number);
}

fn optVoid(number: u32) ?void {
    return run.event(.optVoid, number);
}

fn errInt(number: u32) Failure!u32 {
    return run.event(.errInt, number);
}

fn errFlag(number: u32) Failure!bool {
    return run.event(.errFlag, number);
}

fn errVoid(number: u32) Failure!void {
    return run.event(.errVoid, number);
}

// Functions that are not events.

fn count() u32 {
    return run.random(u32);
}

fn fromFlag(value: bool) u32 {
    return if (value) run.random(u32) else 0;
}

fn add(left: u32, right: u32) u32 {
    return left +% right;
}

fn use(_: u32) void {}

fn ignore(_: Failure) void {}

fn code(failure: Failure) u32 {
    return switch (failure) {
        error.A => 1,
        error.B => 2,
    };
}
