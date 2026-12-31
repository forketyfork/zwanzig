// EXPECT: rule=slice-bounds-engine severity=error message=definitely

// Each offset is computed from the one before it, as in a table of offsets.

const o0 = 0;
const o1 = o0 + 4;
const o2 = o1 + 4;
const o3 = o2 + 4;
const o4 = o3 + 4;
const o5 = o4 + 4;
const o6 = o5 + 4;
const o7 = o6 + 4;
const o8 = o7 + 4;
const o9 = o8 + 4;
const o10 = o9 + 4;
const o11 = o10 + 4;
const o12 = o11 + 4;
const o13 = o12 + 4;
const o14 = o13 + 4;
const o15 = o14 + 4;
const o16 = o15 + 4;
const o17 = o16 + 4;
const o18 = o17 + 4;
const o19 = o18 + 4;
const o20 = o19 + 4;
const o21 = o20 + 4;
const o22 = o21 + 4;
const o23 = o22 + 4;
const o24 = o23 + 4;
const o25 = o24 + 4;
const o26 = o25 + 4;
const o27 = o26 + 4;
const o28 = o27 + 4;
const o29 = o28 + 4;
const o30 = o29 + 4;
const o31 = o30 + 4;
const o32 = o31 + 4;
const o33 = o32 + 4;
const o34 = o33 + 4;
const o35 = o34 + 4;
const o36 = o35 + 4;
const o37 = o36 + 4;
const o38 = o37 + 4;
const o39 = o38 + 4;
const o40 = o39 + 4;

pub fn read() u8 {
    const items = [_]u8{ 1, 2 };
    return items[o40];
}
