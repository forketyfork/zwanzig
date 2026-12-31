// EXPECT: line=11 col=13 end_col=18 rule=swallowed-error
// EXPECT: line=14 rule=swallowed-error
// A block that goes on without the error and an empty prong are not a stated default.
fn parse() error{ Bad, Full }!void {
    return error.Bad;
}

pub fn run(count: *u32) void {
    var failed = false;
    _ = &failed;
    parse() catch |err| switch (err) {
        error.Bad, error.Full => {},
    };
    parse() catch |err| switch (err) {
        error.Bad => failed = true,
        error.Full => unreachable,
    };
    _ = count;
}
