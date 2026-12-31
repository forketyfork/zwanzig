// `x.? = v` proves that `x` is not null only for `x` itself, and only where it runs.
// EXPECT: line=9 rule=optional-unwrap message=forced optional unwrap
// EXPECT: line=10 rule=optional-unwrap message=forced optional unwrap
// EXPECT: line=16 rule=optional-unwrap message=forced optional unwrap
// EXPECT: line=20 rule=optional-unwrap message=forced optional unwrap
extern fn next() ?u8;

pub fn otherElement(slots: *[2]?u8) u8 {
    slots[0].? = 5;
    return slots[1].?;
}

pub fn onOnePath(flag: bool) u8 {
    var x: ?u8 = next();
    const y: u8 = if (flag) blk: {
        x.? = 5;
        break :blk 1;
    } else 2;
    _ = y;
    return x.?;
}
