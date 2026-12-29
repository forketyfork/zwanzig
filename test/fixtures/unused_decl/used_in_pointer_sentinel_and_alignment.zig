// Test: a constant used only as the sentinel or the alignment of a pointer type is used
// EXPECT: none
const std = @import("std");
const terminator: u8 = 0;
const alignment = 16;

pub fn length(text: [*:terminator]const u8) usize {
    return std.mem.len(text);
}

pub fn first(buffer: []align(alignment) u8) u8 {
    return buffer[0];
}
