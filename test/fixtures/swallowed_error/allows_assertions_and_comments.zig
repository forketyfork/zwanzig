// EXPECT: none
// The handler asserts that the error does not happen, or a comment gives the reason.
fn write() error{ Full, Closed }!void {
    return error.Full;
}

pub fn asserted() void {
    write() catch |err| switch (err) {
        error.Full => unreachable,
        error.Closed => @panic("closed"),
    };
}

// The inner handler of this one is not reported either.
pub fn nested(out: *u32) void {
    write() catch |err| switch (err) {
        error.Full, error.Closed => {
            write() catch unreachable;
            out.* = 1;
        },
    };
}

pub fn explained(count: *u32) void {
    write() catch {
        // The next write sends what is left.
        count.* += 1;
    };
    write() catch |err| switch (err) {
        // The reader notices both on its own.
        error.Full, error.Closed => {},
    };
    write() catch // Lost writes are counted by the device.
        {
            count.* += 1;
        };
}

pub fn comptimeAsserted() void {
    write() catch comptime unreachable;
}

// A jump that stays in the handler does not leave it.
pub fn loops(n: *u32) void {
    write() catch {
        while (n.* < 10) : (n.* += 1) {
            if (n.* == 1) continue;
            if (n.* == 2) break;
        }
        inner: {
            if (n.* == 3) break :inner;
        }
        unreachable;
    };
}
