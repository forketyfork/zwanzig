const std = @import("std");

test "null on this path" {
    const p = next();
    if (p == null) {
        const v = p.?;
        try std.testing.expectEqual(1, v);
    }
}

test "helper" {
    try helper(next());
}

fn helper(p: ?u8) !void {
    const v = p.?;
    try std.testing.expectEqual(1, v);
}

fn next() ?u8 {
    return 1;
}

// EXPECT: line=6 rule=optional-unwrap severity=warning message=forced optional unwrap
// EXPECT: line=16 rule=optional-unwrap severity=warning message=forced optional unwrap
