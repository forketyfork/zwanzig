// EXPECT: none
const std = @import("std");

const Pair = struct { a: u8, b: u32 };

const Holder = struct {
    gpa: std.mem.Allocator,

    fn text(self: *Holder) ![]u8 {
        var buf: [4]u8 = undefined;
        return self.gpa.dupe(u8, &buf);
    }

    fn pairs(self: *Holder) ![]Pair {
        var buf: [4]Pair = undefined;
        return self.gpa.dupe(Pair, &buf);
    }
};
