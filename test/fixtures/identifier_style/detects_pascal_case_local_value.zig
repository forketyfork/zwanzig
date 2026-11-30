// EXPECT: line=13 rule=identifier-style
// EXPECT: line=14 rule=identifier-style
// EXPECT: line=15 rule=identifier-style
// EXPECT: line=16 rule=identifier-style
// EXPECT: line=17 rule=identifier-style
// EXPECT: line=18 rule=identifier-style

fn compute() u32 {
    return 1;
}

fn values(a_arg: u32, maybe: ?u32) u32 {
    const LocalVal = 10;
    const LocalCall = compute();
    const Cast = @as(u32, 5);
    const Fallback = maybe orelse a_arg;
    const Picked = if (a_arg > 1) a_arg else 0;
    var A = a_arg;
    A += LocalVal + LocalCall + Cast + Fallback + Picked;
    return A;
}
