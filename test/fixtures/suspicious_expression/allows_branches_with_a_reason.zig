// EXPECT: none
fn commented(c: bool) u32 {
    return if (c)
        1
    else
        // The peer has no version yet, so it gets the same answer.
        1;
}

fn commentAtTheEnd(c: bool, n: *u32) void {
    if (c) {
        n.* += 1;
    } else {
        n.* += 1; // same for the old protocol
    }
}

fn captures(p: anyerror!u32) void {
    if (p) |x| use(x) else |x| use(x);
}

fn empty(c: bool) void {
    if (c) {} else {}
}

fn use(x: anytype) void {
    _ = x;
}
