// A guard stays where two paths join, also when only one of them has a call that can change the
// optional: neither path finds it null.
// EXPECT: none
extern fn open() ?u8;
extern fn log() void;
extern fn touch(p: *?u8) void;
var shared: ?u8 = null;

pub fn assignedOnBothPaths(first: bool, verbose: bool) u8 {
    var file: ?u8 = null;
    if (first) {
        file = open() orelse return 0;
    } else {
        file = open() orelse return 1;
    }
    if (verbose) touch(&file);
    return file.?;
}

pub fn literal(flag: bool) u8 {
    var x: ?u8 = 5;
    if (flag) touch(&x);
    return x.?;
}

pub fn inLoop(n: usize) u8 {
    shared = open() orelse return 0;
    for (0..n) |_| log();
    return shared.?;
}

const Item = struct { name: ?u8, code: ?u8 };

/// The type of the capture is not known, so nothing shows that the call can change it.
pub fn captureOfUnknownType(items: anytype) u8 {
    var sum: u8 = 0;
    while (items.next()) |item| {
        if (item.name == null) return sum;
        log();
        const value = item.name orelse item.code.?;
        sum +%= value;
    }
    return sum;
}
