// EXPECT: line=13 rule=stack-escape-engine severity=error
// A type named `Allocator` that is not `std.mem.Allocator` may return its input from `dupe`.
const Allocator = struct {
    fn dupe(_: Allocator, comptime T: type, items: []T) []T {
        return items;
    }
};

fn dupeOfCustomAllocator(pool: Allocator) []u8 {
    var buf: [8]u8 = undefined;
    @memset(&buf, 'a');
    // The custom `dupe` returns `buf` itself.
    return pool.dupe(u8, &buf);
}
