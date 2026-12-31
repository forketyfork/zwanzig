// EXPECT: none
// A project chooses the styles of its names (#362).
// CONFIG: {"rules": {"identifier-style": {"constants": ["snake_case", "SCREAMING_SNAKE_CASE"], "functions": ["snake_case"], "types": ["PascalCase", "snake_case", "SCREAMING_SNAKE_CASE"]}}}
const std = @import("std");

pub const MAX_SIZE = 16;
pub const plain_value = 1;

pub const file_info = struct { size: u32 };
pub const FILE_INFO = struct { size: u32 };

pub fn read_block() void {}

pub fn block_type(comptime T: type) type {
    return struct { value: T };
}

pub fn run(on_done: *const fn () void) void {
    on_done();
}
