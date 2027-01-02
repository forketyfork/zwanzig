// zwanzig-disable: unused-decl
const std = @import("std");
const Allocator = std.mem.Allocator;

// The arena is in another struct, or in another field of the struct.

const Report = struct {
    gpa: Allocator,
    temp: Allocator,

    fn add(self: *Report) !usize {
        const text = try self.gpa.alloc(u8, 4);
        const copy = try self.temp.dupe(u8, text);
        return copy.len;
    }
};

const Other = struct {
    temp: Allocator,

    fn add(self: *Other) !usize {
        const text = try self.temp.alloc(u8, 4);
        return text.len;
    }
};

pub fn run(gpa: Allocator) !usize {
    var state: std.heap.ArenaAllocator = .init(gpa);
    defer state.deinit();
    var report: Report = .{ .gpa = gpa, .temp = state.allocator() };
    var other: Other = .{ .temp = gpa };
    return try report.add() + try other.add();
}

// EXPECT: line=12 rule=store-violations-engine severity=error message=resource leak
// EXPECT: line=22 rule=store-violations-engine severity=error message=resource leak
