// After a compound assignment, the old value and the old path conditions do not count.
// EXPECT: none
pub fn incrementFromZero() u8 {
    var x: u8 = 0;
    x += 1;
    return 10 / x;
}

pub fn orSetsABit() u8 {
    var x: u8 = 0;
    x |= 4;
    return 10 / x;
}

pub fn wrapsAwayFromZero() u8 {
    var x: u8 = 0;
    x -%= 1;
    return 10 / x;
}

pub fn saturatesAtMax() u8 {
    var x: u8 = 0;
    x +|= 200;
    x +|= 200;
    return 10 / x;
}

pub fn unknownOperand(step: u8) u8 {
    var x: u8 = 0;
    x += step;
    return 10 / x;
}

pub fn afterZeroGuard(n: u32) u32 {
    var x = n;
    x = n;
    if (x == 0) {
        x += 1;
        return 10 / x;
    }
    return 0;
}

pub fn countedInLoop(items: []const u32) u32 {
    var count: u32 = 0;
    var sum: u32 = 0;
    for (items) |item| {
        count += 1;
        sum += item / count;
    }
    return sum;
}

pub fn countedInWhile(n: u32) u32 {
    var i: u32 = 0;
    var sum: u32 = 0;
    while (i < n) {
        i += 1;
        sum += n / i;
    }
    return sum;
}

pub fn floatAccumulator(step: f64) f64 {
    var total: f64 = 1;
    total -= 1.5;
    total += step;
    return 10 / total;
}

pub fn elementTarget() u8 {
    var values = [_]u8{ 0, 0 };
    values[0] += 1;
    return 10 / values[0];
}

const Counter = struct { hits: u32 };

pub fn fieldTarget(counter: *Counter) u32 {
    if (counter.hits == 0) {
        counter.hits += 1;
        return 10 / counter.hits;
    }
    return 0;
}

pub fn pointeeTarget(value: *u32) u32 {
    if (value.* == 0) {
        value.* += 1;
        return 10 / value.*;
    }
    return 0;
}

pub fn widthNotKnown(a: Index) Index {
    var x: Index = 0;
    x +%= 1;
    return a / x;
}

const Index = u16;
