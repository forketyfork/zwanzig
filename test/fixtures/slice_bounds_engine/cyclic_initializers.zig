// EXPECT: rule=slice-bounds-engine severity=error message=definitely

// The code does not compile. The value of a constant that depends on itself is unknown.

pub fn selfReference(buf: [4]u8) u8 {
    const i = i + 1;
    return buf[i];
}

pub fn selfReferenceOfAnArray() u8 {
    const items = items orelse items;
    return items[3];
}

const first = second + second;
const second = first + first;

pub fn mutualReference(buf: [4]u8) u8 {
    return buf[first];
}

pub fn onlyOneArmIsCyclic() u8 {
    const items = [_]u8{ 1, 2 };
    const i = i orelse 7;
    return items[i];
}
