// What a condition says about `n` through another variable holds when that variable has ended.

extern fn num() u32;

pub fn lessThanChecked(d: u32, n: u32) u32 {
    {
        const i = num();
        if (i >= n or i < 4) return 0;
    }
    if (n < 3) {
        const zero: u32 = 0;
        return d / zero;
    }
    return 1;
}

pub fn lessThanConstant(d: u32, n: u32) u32 {
    {
        const i: u32 = 5;
        if (i >= n) return 0;
    }
    if (n < 3) {
        const zero: u32 = 0;
        return d / zero;
    }
    return 1;
}

pub fn equalToNotZero(d: u32, n: u32) u32 {
    {
        const i = num();
        if (i != n) return 0;
        if (i == 0) return 0;
    }
    if (n == 0) {
        const zero: u32 = 0;
        return d / zero;
    }
    return 1;
}

// EXPECT: none
