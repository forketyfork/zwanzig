// EXPECT: line=10 col=23 end_col=28 rule=swallowed-error
// EXPECT: line=11 rule=swallowed-error
// CONFIG: {"rules": {"swallowed-error": {"report_defaults": true}}}

fn parse() error{Bad}!u32 {
    return error.Bad;
}

pub fn run() void {
    const a = parse() catch 0;
    const b: ?u32 = parse() catch null;
    _ = .{ a, b };
}
