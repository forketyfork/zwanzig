// EXPECT: line=20 rule=unused-decl severity=warning message=Declaration 'notRead' is never used
const std = @import("std");

fn step(comptime tables: type) u32 {
    return if (tables.adjust) 1 else 2;
}

fn limit(value: anytype) u32 {
    return value.maximum;
}

fn copy(gpa: std.mem.Allocator) void {
    gpa.notRead();
    std.mem.notRead();
}

const Local = struct {
    const adjust = false;
    const maximum = 3;
    const notRead = 4;
};

pub fn main() void {
    _ = step(Local);
    _ = limit(Local);
    copy(undefined);
}
