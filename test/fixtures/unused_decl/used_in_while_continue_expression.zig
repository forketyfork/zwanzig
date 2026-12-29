// Test: a declaration used only in the continue expression of a while is used
// EXPECT: none
const step: usize = 2;

fn advance(index: *usize) void {
    index.* += 1;
}

pub fn count(limit: usize) usize {
    var total: usize = 0;
    var i: usize = 0;
    while (i < limit) : (i += step) total += 1;
    var j: usize = 0;
    while (j < limit) : (advance(&j)) total += 1;
    return total;
}
