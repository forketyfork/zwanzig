// A null check says nothing about the value that the optional gets from a later assignment.
// EXPECT: line=24 rule=optional-unwrap message=forced optional unwrap
// EXPECT: line=31 rule=optional-unwrap message=forced optional unwrap
// EXPECT: line=38 rule=optional-unwrap message=forced optional unwrap
// EXPECT: line=47 rule=optional-unwrap message=forced optional unwrap
// EXPECT: line=56 rule=optional-unwrap message=forced optional unwrap
// EXPECT: line=64 rule=optional-unwrap message=forced optional unwrap
// EXPECT: line=71 rule=optional-unwrap message=forced optional unwrap
// EXPECT: line=80 rule=optional-unwrap message=forced optional unwrap
// EXPECT: line=90 rule=optional-unwrap message=forced optional unwrap
// EXPECT: line=96 rule=optional-unwrap message=forced optional unwrap
// EXPECT: line=102 rule=optional-unwrap message=forced optional unwrap
const std = @import("std");

const Box = struct { value: ?u8 };

fn next() ?u8 {
    return null;
}

fn afterReassignmentToNull(p: ?u8) u8 {
    var x = p;
    x = null;
    return x.?;
}

fn afterExpect(p: ?u8) !u8 {
    var x = p;
    try std.testing.expect(x != null);
    x = null;
    return x.?;
}

fn afterAssert(p: ?u8) u8 {
    var x = p;
    std.debug.assert(x != null);
    x = next();
    return x.?;
}

fn insideIf(p: ?u8) u8 {
    var x = p;
    if (x != null) {
        if (p == 0) {
            x = null;
        }
        return x.?;
    }
    return 0;
}

fn insideIfExpression(p: ?u8) u8 {
    var x = p;
    return if (x != null) blk: {
        x = next();
        break :blk x.?;
    } else 0;
}

fn afterEarlyReturn(p: ?u8) u8 {
    var x = p;
    if (x == null) return 0;
    x = next();
    return x.?;
}

fn afterTry(p: ?u8) !u8 {
    var x = p;
    x = try std.fmt.parseInt(u8, "1", 10);
    x = null;
    return x.?;
}

fn afterTryInNestedStatement(p: ?u8, reset: bool) !u8 {
    var x = p;
    x = try std.fmt.parseInt(u8, "1", 10);
    if (reset) {
        x = null;
    }
    return x.?;
}

fn afterSwitch(p: ?u8) u8 {
    var x = p;
    switch (x) {
        null => return 0,
        else => {},
    }
    x = next();
    return x.?;
}

fn fieldAfterExpect(box: *Box) !u8 {
    try std.testing.expect(box.value != null);
    box.value = null;
    return box.value.?;
}

fn fieldAfterEarlyReturn(box: *Box) u8 {
    if (box.value == null) return 0;
    box.value = next();
    return box.value.?;
}
