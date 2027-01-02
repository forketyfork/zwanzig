// zwanzig-disable: unused-decl
const std = @import("std");
const Allocator = std.mem.Allocator;

// The code that makes the struct fills the field with an arena. The code that allocates sees only
// a field of the type `Allocator`.

const Report = struct {
    alloc: Allocator,

    fn add(self: *Report, name: []const u8) !usize {
        const text = try std.fmt.allocPrint(self.alloc, "{s}!", .{name});
        return text.len;
    }
};

fn compare(report: *Report, name: []const u8) !usize {
    const text = try std.fmt.allocPrint(report.alloc, "{s}?", .{name});
    return text.len;
}

pub fn typedVariable(gpa: Allocator) !usize {
    var state: std.heap.ArenaAllocator = .init(gpa);
    defer state.deinit();
    var report: Report = .{ .alloc = state.allocator() };
    return try report.add("a") + try compare(&report, "b");
}

const Parser = struct {
    memory: Allocator,

    fn init(memory: Allocator) Parser {
        return .{ .memory = memory };
    }

    fn parse(self: *const Parser) !usize {
        const buf = try self.memory.alloc(u8, 4);
        return buf.len;
    }
};

pub fn throughInit(gpa: Allocator) !usize {
    var state = std.heap.ArenaAllocator.init(gpa);
    defer state.deinit();
    const parser = Parser.init(state.allocator());
    return parser.parse();
}

const Late = struct { temp: Allocator = undefined };

pub fn assigned(gpa: Allocator, late: *Late) !void {
    var state = std.heap.ArenaAllocator.init(gpa);
    defer state.deinit();
    late.temp = state.allocator();
    _ = try useLate(late);
}

fn useLate(late: *Late) !usize {
    const buf = try late.temp.alloc(u8, 4);
    return buf.len;
}

// EXPECT: none
