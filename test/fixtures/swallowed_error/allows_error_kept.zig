// EXPECT: none
// The handler reads the error as a value, so it is not lost (#321).
fn parse() error{Bad}!u32 {
    return error.Bad;
}

const Result = union(enum) { ok: u32, failed: anyerror };

pub fn stored(out: *anyerror) u32 {
    const n = parse() catch |err| blk: {
        out.* = err;
        break :blk 0;
    };
    return n;
}

pub fn field() Result {
    var result: Result = .{ .ok = 0 };
    _ = parse() catch |err| {
        result = .{ .failed = err };
    };
    return result;
}

pub fn yielded() anyerror {
    var last: anyerror = error.None;
    _ = parse() catch |err| blk: {
        last = err;
        break :blk 0;
    };
    return last;
}

pub fn prong(out: *anyerror) void {
    _ = parse() catch |err| switch (err) {
        else => |e| {
            out.* = e;
            return;
        },
    };
}
