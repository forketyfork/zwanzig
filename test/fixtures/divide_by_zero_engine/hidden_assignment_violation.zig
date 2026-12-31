// The control flow graph does not show each assignment, but the branch on the assigned variable is
// reachable.
// EXPECT: line=25 rule=divide-by-zero-engine severity=error message=division by zero
// EXPECT: line=40 rule=divide-by-zero-engine severity=error message=division by zero
// EXPECT: line=51 rule=divide-by-zero-engine severity=error message=division by zero
const Box = struct { flag: bool = false };

extern fn next() ?u8;
extern fn read() anyerror!?u8;
extern fn use(_: u8) void;
extern fn set(flag: *bool) void;

pub fn beforeBreak(d: u8) u8 {
    var failed = false;
    while (true) {
        const value = next() orelse {
            failed = true;
            break;
        };
        use(value);
    }

    if (failed) {
        const zero: u8 = 0;
        return d / zero;
    }
    return 0;
}

pub fn inLoopCondition(d: u8) u8 {
    var failed = false;
    while (read() catch blk: {
        failed = true;
        break :blk null;
    }) |value| use(value);

    if (failed) {
        const zero: u8 = 0;
        use(d);
        return d / zero;
    }
    return 0;
}

pub fn throughFieldBuiltin(d: u8) u8 {
    var box: Box = .{};
    box.flag = false;
    set(&@field(box, "flag"));
    if (box.flag) {
        const zero: u8 = 0;
        return d / zero;
    }
    return 0;
}
