// A condition can get its value in more ways than the engine follows one by one. Then it guards
// nothing, and the facts of the value that needs all operands stay complete.
// EXPECT: line=8 rule=optional-unwrap message=forced optional unwrap
const O = ?u8;

pub fn many(a: O, b: O, c: O, d: O, e: O, f: O, g: O, h: O, i: O, j: O) u8 {
    if (a == null or b == null or c == null or d == null or e == null or f == null or g == null or h == null or i == null or j == null) {
        const first = a.?;
        return first;
    }
    const sum = a.? +% b.? +% c.? +% d.? +% e.? +% f.? +% g.? +% h.? +% i.? +% j.?;
    return sum;
}
