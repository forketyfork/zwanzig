// EXPECT: none
const dep = @import("dep");

const Shape = union(enum) { a: type, b: type, c: u8 };

pub fn size(comptime shape: Shape, comptime iterator: anytype) usize {
    if (dep.Child(u8)) |Inner| return @sizeOf(Inner);
    inline while (iterator.next()) |T| return @sizeOf(T);
    return switch (shape) {
        .a, .b => |T| @sizeOf(T),
        .c => 0,
    };
}

pub fn sum(comptime types: []const type) usize {
    var n: usize = 0;
    for (types[1..]) |T| n += @sizeOf(T);
    for (types[0..1]) |T| n += @sizeOf(T);
    return n;
}
