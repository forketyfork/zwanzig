// A division is checked with the states of its own statement, not with the ones of a jump inside
// the statement or of a `continue` to the same switch.

extern fn next() u8;
extern fn log() void;

pub fn afterOrelse(n: ?u32) u32 {
    var d: u32 = 0;
    const r = (n orelse blk: {
        d = 5;
        break :blk 1;
    }) / d;
    return r;
}

pub fn inSwitchOperand(n: u8) u8 {
    var d: u8 = 1;
    sw: switch (n / d) {
        1 => {
            d = 0;
            continue :sw next();
        },
        else => return d,
    }
}

pub fn inContinueValue(n: u8) u8 {
    var d: u8 = 1;
    sw: switch (n) {
        1 => {
            d = 0;
            continue :sw n / d;
        },
        else => return d,
    }
}

pub fn afterLoopWithBreakInContinueExpression(n: u32) u32 {
    while (true) : (maybe() orelse break) {}
    const d: u32 = 0;
    return n / d;
}

pub fn afterComptimeBlock(n: u32, comptime a: bool) u32 {
    const d: u32 = 0;
    outer: {
        log();
        const x = comptime blk: {
            if (a) break :outer;
            break :blk 1;
        };
        return (n + x) / d;
    }
    return 0;
}

fn maybe() ?void {
    return null;
}

// EXPECT: line=12 rule=divide-by-zero-engine
// EXPECT: line=32 rule=divide-by-zero-engine severity=error
// EXPECT: line=41 rule=divide-by-zero-engine severity=error
// EXPECT: line=52 rule=divide-by-zero-engine severity=error
