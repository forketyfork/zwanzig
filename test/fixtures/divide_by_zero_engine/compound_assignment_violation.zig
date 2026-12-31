// A compound assignment gives the variable the computed value.
// EXPECT: line=20 rule=divide-by-zero-engine severity=error end_col=16 message=division by zero
// EXPECT: line=26 rule=divide-by-zero-engine severity=error message=division by zero
// EXPECT: line=32 rule=divide-by-zero-engine severity=error message=division by zero
// EXPECT: line=38 rule=divide-by-zero-engine severity=error message=division by zero
// EXPECT: line=44 rule=divide-by-zero-engine severity=error message=division by zero
// EXPECT: line=50 rule=divide-by-zero-engine severity=error message=division by zero
// EXPECT: line=56 rule=divide-by-zero-engine severity=error message=division by zero
// EXPECT: line=62 rule=divide-by-zero-engine severity=error message=division by zero
// EXPECT: line=68 rule=divide-by-zero-engine severity=error message=division by zero
// EXPECT: line=74 rule=divide-by-zero-engine severity=error message=division by zero
// EXPECT: line=82 rule=divide-by-zero-engine severity=error message=division by zero
// EXPECT: line=89 rule=divide-by-zero-engine severity=error message=division by zero
// EXPECT: line=97 rule=divide-by-zero-engine severity=error message=division by zero
// EXPECT: line=108 rule=divide-by-zero-engine severity=error message=division by zero
// EXPECT: line=118 rule=divide-by-zero-engine severity=error message=division by zero
pub fn subtractToZero() u8 {
    var x: u8 = 1;
    x -= 1;
    return 10 / x;
}

pub fn wrapToZero() u8 {
    var x: u8 = 255;
    x +%= 1;
    return 10 / x;
}

pub fn saturateAtZero() u8 {
    var x: u8 = 0;
    x -|= 1;
    return 10 / x;
}

pub fn multiplyByZero() u32 {
    var x: u32 = 5;
    x *= 0;
    return 10 / x;
}

pub fn divideToZero() u32 {
    var x: u32 = 4;
    x /= 8;
    return 10 / x;
}

pub fn remainderIsZero() u32 {
    var x: u32 = 4;
    x %= 2;
    return 10 / x;
}

pub fn shiftOutAllBits() u8 {
    var x: u8 = 0x80;
    x <<= 1;
    return 10 / x;
}

pub fn shiftRightToZero() u32 {
    var x: u32 = 4;
    x >>= 3;
    return 10 / x;
}

pub fn maskToZero() u32 {
    var x: u32 = 4;
    x &= 3;
    return 10 / x;
}

pub fn xorWithItself() u32 {
    var x: u32 = 4;
    x ^= 4;
    return 10 / x;
}

pub fn operandIsLocalConstant() u32 {
    const step: u32 = 2;
    var x: u32 = 4;
    x -= step;
    x -= step;
    return 10 / x;
}

pub fn pointerSizedCounter() usize {
    var x: usize = 2;
    x -= 1;
    x -%= 1;
    return 10 / x;
}

pub fn zeroInsideLoop(items: []const u32) u32 {
    var divisor: u32 = 1;
    divisor -= 1;
    var sum: u32 = 0;
    for (items) |item| {
        sum += item / divisor;
    }
    return sum;
}

pub fn continueExpression(n: u32) u32 {
    var divisor: u32 = 3;
    divisor -= 3;
    var i: u32 = 0;
    var sum: u32 = 0;
    while (i < n) : (i += 1) {
        sum += i / divisor;
    }
    return sum;
}

pub fn declaredInsideLoop(items: []const u32) u32 {
    var sum: u32 = 0;
    for (items) |item| {
        var divisor: u32 = 2;
        divisor -= 2;
        sum += item / divisor;
    }
    return sum;
}
