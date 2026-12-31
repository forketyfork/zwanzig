// An optional that differs from a value can still be null.
// EXPECT: line=8 rule=optional-unwrap severity=warning
// EXPECT: line=14 rule=optional-unwrap severity=warning
// EXPECT: line=21 rule=optional-unwrap severity=warning
const std = @import("std");
pub fn number(x: ?u8) u8 {
    if (x == 5) return 0;
    const value = x.?;
    return value;
}

pub fn boolean(x: ?bool) bool {
    if (x == true) return false;
    const value = x.?;
    return value;
}

const Mode = enum { fast, slow };

pub fn comparedPayload(mode: ?Mode) bool {
    std.debug.assert(mode.? == .fast);
    const value = mode.?;
    return value == .slow;
}
