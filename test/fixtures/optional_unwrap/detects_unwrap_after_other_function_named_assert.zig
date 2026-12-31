// A function of the file that is named like an assertion proves nothing.
// EXPECT: line=8 rule=optional-unwrap message=forced optional unwrap
// EXPECT: line=14 rule=optional-unwrap message=forced optional unwrap
fn assert(_: bool) void {}

pub fn local(p: ?u8) u8 {
    assert(p != null);
    const x = p.?;
    return x;
}

pub fn parameter(p: ?u8, expect: fn (bool) void) u8 {
    expect(p != null);
    const x = p.?;
    return x;
}
