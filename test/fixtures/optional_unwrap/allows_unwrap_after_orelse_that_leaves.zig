// Where the code goes on after `x orelse <exit>`, `x` is not null, wherever the `orelse` stands.

fn log() void {}

pub fn inOperand(x: ?u8) u8 {
    const y = 1 + (x orelse return 0);
    return y + x.?;
}

pub fn withBlock(x: ?u8) u8 {
    _ = x orelse {
        log();
        return 0;
    };
    return x.?;
}

pub fn inArgument(x: ?u8) u8 {
    while (true) {
        const y = @max(1, x orelse break);
        return y + x.?;
    }
    return 0;
}

// EXPECT: none
