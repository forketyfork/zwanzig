// Two pointers can point to the same value, so a write through one of them changes what is known
// about the other one. The branch on the new value is reachable.
// EXPECT: line=14 rule=divide-by-zero-engine severity=error message=division by zero
// EXPECT: line=26 rule=divide-by-zero-engine severity=error message=division by zero
const Slot = struct { flag: bool, count: u8 };
const Holder = struct { slot: Slot };

pub fn sameField(a: *Slot, b: *Slot, d: u8) u8 {
    if (a.flag) return 0;
    b.flag = true;
    if (a.flag) {
        const zero: u8 = 0;
        b.count = 1;
        return d / zero;
    }
    return 1;
}

pub fn wholeStruct(holder: *Holder, d: u8) u8 {
    const slot = &holder.slot;
    if (slot.flag) return 0;
    holder.slot = .{ .flag = true, .count = 0 };
    if (slot.flag) {
        const zero: u8 = 0;
        holder.slot.count = 1;
        return d / zero;
    }
    return 1;
}
