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

// EXPECT: line=23 rule=return-local-ptr severity=warning
// EXPECT: line=28 rule=return-local-ptr severity=warning
// EXPECT: line=33 rule=return-local-ptr severity=warning
