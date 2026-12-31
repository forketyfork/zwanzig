// EXPECT: line=11 col=13 end_col=18 rule=swallowed-error
// EXPECT: line=14 rule=swallowed-error
// EXPECT: line=18 rule=swallowed-error
// EXPECT: line=22 rule=swallowed-error
// EXPECT: line=28 rule=swallowed-error
fn write() error{ Full, Closed }!void {
    return error.Full;
}

pub fn dropped(count: *u32) void {
    write() catch |err| switch (err) {
        error.Full, error.Closed => {},
    };
    write() catch |err| {
        _ = err;
        count.* += 1;
    };
    write() catch |err| {
        _ = &err;
        count.* += 1;
    };
    write() catch |err| {
        if (err == error.Full) count.* += 1;
    };
    // A comment above the statement says nothing about the handler.
    var failed = false;
    _ = &failed;
    write() catch |err| switch (err) {
        error.Full => unreachable,
        error.Closed => {
            failed = true;
        },
    };
}
