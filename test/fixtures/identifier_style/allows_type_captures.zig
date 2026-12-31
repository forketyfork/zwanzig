// EXPECT: none
// A capture or a parameter that holds a type is TitleCase (#318).
const signatures = @import("signatures").all;
const types = [_]type{ u8, u16 };

pub fn total() usize {
    var n: usize = 0;
    inline for (.{ u8, u16 }) |T| n += @sizeOf(T);
    inline for ([_]type{ u8, u16 }) |Int| n += @sizeOf(Int);
    inline for (&.{ f16, f32 }) |Float| n += @sizeOf(Float);
    inline for (types) |Element| n += @sizeOf(Element);
    return n;
}

pub fn Pick(comptime Maybe: ?type) type {
    return if (Maybe) |Inner| Inner else void;
}

pub fn size(comptime T: type) usize {
    return switch (T) {
        u8, u16 => |Int| @sizeOf(Int),
        else => 0,
    };
}

pub fn Apply(comptime Wrap: fn (comptime T: type) type) type {
    return Wrap(u8);
}

// What an unresolved operand binds in a comptime construct may be a type.
pub fn unresolved(comptime info: anytype) void {
    inline for (info.fields) |F| _ = F;
    inline for (signatures) |S| _ = S;
}
