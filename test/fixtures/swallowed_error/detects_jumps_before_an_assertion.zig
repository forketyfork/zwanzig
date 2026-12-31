// EXPECT: line=13 col=21 end_col=26 rule=swallowed-error
// EXPECT: line=17 rule=swallowed-error
// EXPECT: line=21 rule=swallowed-error
// EXPECT: line=27 rule=swallowed-error
// The last statement asserts, but a jump before it goes on in the function (#321).
fn write() error{ Full, Closed }!void {
    return error.Full;
}

pub fn run(n: *u32) void {
    outer: {
        while (n.* < 10) : (n.* += 1) {
            write() catch {
                if (n.* == 0) continue;
                unreachable;
            };
            write() catch {
                if (n.* == 1) break;
                unreachable;
            };
            write() catch {
                if (n.* == 2) break :outer;
                unreachable;
            };
        }
    }
    write() catch |err| switch (err) {
        error.Full => blk: {
            break :blk;
        },
        error.Closed => unreachable,
    };
}
