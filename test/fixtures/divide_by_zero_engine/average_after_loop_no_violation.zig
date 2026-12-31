// Every loop has a path where it ends at once. That `i < n` is false for `i = 0` there is no reason
// to think that `n` is zero.
// EXPECT: none
// CONFIG: {"use_widening": false}
extern fn work() usize;

pub fn average(n: usize) usize {
    var i: usize = 0;
    var sum: usize = 0;
    while (i < n) : (i += 1) sum += work();
    return sum / n;
}

pub fn averageOfOne(n: usize) usize {
    var i: usize = 0;
    var sum: usize = 0;
    while (i < n) : (i += 1) {
        sum += work();
        if (sum > 100) return 1;
        break;
    }
    return sum / n;
}

pub fn nested(n: usize, m: usize) usize {
    var i: usize = 0;
    var sum: usize = 0;
    while (i < n) : (i += 1) {
        var j: usize = 0;
        while (j < m) : (j += 1) sum += work();
        sum += sum / m;
    }
    return sum / n;
}
