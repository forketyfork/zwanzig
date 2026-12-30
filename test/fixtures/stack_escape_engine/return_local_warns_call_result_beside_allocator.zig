// Calls that are not allocating methods of an allocator still return the local buffer.
const std = @import("std");

fn fill(buf: []u8) []u8 {
    @memset(buf, 'a');
    return buf[0..2];
}

const Cache = struct {
    fn dupe(_: *Cache, comptime T: type, items: []T) []T {
        return items;
    }
};

const Pool = struct {
    fn create(_: *Pool, items: []u8) []u8 {
        return items;
    }
};

fn trimOfBufPrint() []const u8 {
    var buf: [8]u8 = undefined;
    return std.mem.trim(u8, std.fmt.bufPrint(&buf, " {d} ", .{42}) catch unreachable, " ");
}

fn dupeOfNonAllocator(cache: *Cache) []u8 {
    var buf: [8]u8 = undefined;
    return cache.dupe(u8, fill(&buf));
}

fn createOfParamNotAllocator(gpa: *Pool) []u8 {
    var buf: [8]u8 = undefined;
    return gpa.create(fill(&buf));
}

fn dupeOfPointerElements(gpa: std.mem.Allocator) ![][]u8 {
    var buf: [8]u8 = undefined;
    return gpa.dupe([]u8, &[_][]u8{&buf});
}

fn dupeFromLocalBufferAllocator() ![]u8 {
    var backing: [64]u8 = undefined;
    var fba = std.heap.FixedBufferAllocator.init(&backing);
    var buf: [8]u8 = undefined;
    return fba.allocator().dupe(u8, fill(&buf));
}

fn dupeFromLocalAllocatorAlias() ![]u8 {
    var backing: [64]u8 = undefined;
    var fba = std.heap.FixedBufferAllocator.init(&backing);
    const allocator = fba.allocator();
    var buf: [8]u8 = undefined;
    return allocator.dupe(u8, fill(&buf));
}

// EXPECT: line=23 rule=stack-escape-engine severity=error
// EXPECT: line=28 rule=stack-escape-engine severity=error
// EXPECT: line=33 rule=stack-escape-engine severity=error
// EXPECT: line=38 rule=stack-escape-engine severity=error
// EXPECT: line=45 rule=stack-escape-engine severity=error
// EXPECT: line=53 rule=stack-escape-engine severity=error
