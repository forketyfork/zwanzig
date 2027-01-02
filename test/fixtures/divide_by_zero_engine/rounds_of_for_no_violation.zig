// A loop over an array with elements runs, and two loops over the same slice both run or both do
// not. That a loop can end at once is no reason to think that its input is empty.

const Item = struct { flex: u32, size: u32 };
extern fn work(x: u32) u32;

pub fn constant(n: u32) u32 {
    const weights = [_]u32{ 1, 2, 3 };
    var total: u32 = 0;
    for (weights) |w| total += work(w);
    return n / total;
}

pub fn constantSlice(n: u32) u32 {
    const names: []const []const u8 = &.{ "a", "bc" };
    var total: usize = 0;
    for (names) |name| total += name.len;
    return n / @as(u32, @intCast(total));
}

pub fn same(items: []const Item) u32 {
    var total: u32 = 0;
    for (items) |item| total += work(item.flex);
    var last: u32 = 0;
    for (items, 0..) |item, i| last = item.size / total + @as(u32, @intCast(i));
    return last;
}

const Box = struct { children: []const Item };

pub fn field(self: *const Box) u32 {
    var total: u32 = 0;
    for (self.children) |item| total += work(item.flex);
    var last: u32 = 0;
    for (self.children, 1..) |item, i| last = item.size / total + @as(u32, @intCast(i));
    return last;
}

pub fn average(items: []const u32) usize {
    var sum: usize = 0;
    for (items) |x| sum += work(x);
    for (items) |x| sum += work(x);
    return sum / items.len;
}

pub fn bothEmpty(items: []const Item) u32 {
    var ran = false;
    for (items) |_| ran = true;
    for (items) |item| {
        const zero: u32 = 0;
        if (!ran) return item.size / zero;
    }
    return 0;
}

pub fn rangeTwice(n: usize) usize {
    var sum: usize = 0;
    for (0..n) |i| sum += i;
    const each = sum / n;
    for (0..n) |i| sum += i + each;
    return sum;
}

pub fn afterCallInBody(self: *const Box) u32 {
    var total: u32 = 0;
    for (self.children) |item| total += measure(self, item);
    var last: u32 = 0;
    for (self.children) |item| last = item.size / total;
    return last;
}
extern fn measure(box: *const Box, item: Item) u32;

pub fn checkedBefore(items: []const Item, n: u32) u32 {
    if (items.len == 0) return 0;
    var total: u32 = 0;
    for (items) |item| total += work(item.flex);
    return n / total;
}

pub fn fixedRange(n: u32) u32 {
    var total: u32 = 0;
    for (0..4) |i| total += work(@intCast(i));
    return n / total;
}

// EXPECT: none
