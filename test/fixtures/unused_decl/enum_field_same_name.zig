// EXPECT: line=4 rule=unused-decl severity=warning message=Constant 'red' is never used
const std = @import("std");

const red = 1;

const Color = enum { red, green };

pub fn main() void {
    std.debug.print("{}", .{Color.green});
}
