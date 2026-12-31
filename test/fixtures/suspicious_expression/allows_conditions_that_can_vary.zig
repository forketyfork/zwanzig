// EXPECT: none
const Limits = struct {
    const low = 1;
    const high = 1;
};

fn range(c: u8) bool {
    return c != 1 and c != 2;
}

fn oneOf(c: u8) bool {
    return c == 1 or c == 2;
}

fn sameValue(c: u8) bool {
    return c != 'A' or c != 65 or c != 0x41;
}

fn runtime(c: u8, a: u8, b: u8) bool {
    return c != a or c != b;
}

fn different(c: u8, d: u8) bool {
    return c != 1 or d != 2;
}

fn optional(p: ?u8) bool {
    return p != null or p != 1;
}

fn named(c: u8) bool {
    return c == Limits.low and c == Limits.high;
}

const E = enum { a, b };
fn quoted(e: E) bool {
    return e != .a or e != .a;
}

fn optionalFloat(p: ?f32) bool {
    return p != p;
}
