// The loop can end at once, and nothing shows that the other loop ran.

const Item = struct { flex: u32, size: u32 };
extern fn work(x: u32) u32;

pub fn once(items: []const Item, n: u32) u32 {
    var total: u32 = 0;
    for (items) |item| total += work(item.flex);
    return n / total;
}

pub fn other(items: []const Item, more: []const Item) u32 {
    var total: u32 = 0;
    for (items) |item| total += work(item.flex);
    var last: u32 = 0;
    for (more) |item| last = item.size / total;
    for (items) |item| last += item.size;
    return last;
}

pub fn empty(n: u32) u32 {
    const weights = [_]u32{};
    var total: u32 = 0;
    for (weights) |w| total += w;
    return n / total;
}

pub fn replaced(start: []const Item, next: []const Item) u32 {
    var items = start;
    var total: u32 = 0;
    for (items) |item| total += work(item.flex);
    items = next;
    var last: u32 = 0;
    for (items) |item| last = item.size / total;
    return last;
}

// EXPECT: line=9 rule=divide-by-zero-engine severity=warning message=possible
// EXPECT: line=16 rule=divide-by-zero-engine severity=warning message=possible
// EXPECT: line=25 rule=divide-by-zero-engine severity=warning message=possible
// EXPECT: line=34 rule=divide-by-zero-engine severity=warning message=possible
