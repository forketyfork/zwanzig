// EXPECT: line=6 rule=unused-decl severity=warning message=Constant 'allocator' is never used
// EXPECT: line=7 rule=unused-decl severity=warning message=Type 'Unit' is never used
// An annotated constant is a type only when the annotation is `type`.
const std = @import("std");

const allocator: std.mem.Allocator = undefined;
const Unit: type = u32;
