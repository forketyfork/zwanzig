// The null check guards an unwrap that sits inside a struct initializer.
// EXPECT: none
const S = struct { v: u8 };

pub fn check() S {
    var maybe: ?u8 = null;
    const s = if (maybe != null) S{ .v = maybe.? } else S{ .v = 0 };
    return s;
}
