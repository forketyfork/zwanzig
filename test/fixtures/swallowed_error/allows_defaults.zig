// EXPECT: none
// A handler that is one value or one jump states the outcome at the call (#363).
fn parse() error{ Bad, Full }!u32 {
    return error.Bad;
}

const Mode = enum { fast, slow };
const Pair = struct { a: u32 = 0 };

pub fn values(flag: bool) void {
    const a = parse() catch 0;
    const b: ?u32 = parse() catch null;
    const c: Mode = if (parse()) |_| .fast else |_| .slow;
    const d = parse() catch a;
    const e: Pair = .{ .a = parse() catch @as(u32, 1) };
    const f = parse() catch if (flag) @as(u32, 2) else 3;
    const g = parse() catch |err| switch (err) {
        error.Bad => 1,
        error.Full => 2,
    };
    _ = .{ b, c, d, e, f, g };
}

pub fn jumps(items: []const u32) void {
    for (items) |_| {
        const a = parse() catch continue;
        const b = parse() catch break;
        const c = parse() catch |err| switch (err) {
            error.Bad => continue,
            error.Full => unreachable,
        };
        _ = .{ a, b, c };
    }
    const d = outer: {
        const e = parse() catch break :outer 1;
        break :outer e;
    };
    _ = d;
}
