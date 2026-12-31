// EXPECT: none
pub fn Tag(comptime T: type) type {
    const info = @typeInfo(T).@"union";
    return info.tag_type.?;
}

pub fn count(comptime T: type) usize {
    const info = @typeInfo(T).@"union";
    const I = info.tag_type.?;
    return @typeInfo(I).@"enum".fields.len;
}

pub fn each(comptime f: anytype) usize {
    var n: usize = 0;
    inline for (@typeInfo(@TypeOf(f)).@"fn".params) |param| {
        const P = param.type.?;
        n += @sizeOf(P);
    }
    return n;
}

const Options = struct { size: ?usize = null };

pub fn sized(comptime options: Options) usize {
    const n = options.size.?;
    return n;
}

pub fn block() usize {
    comptime {
        const o: Options = .{ .size = 3 };
        _ = o.size.?;
    }
    const v = comptime find(.{ .size = 4 }).?;
    return v;
}

fn find(o: Options) ?usize {
    return o.size;
}

pub fn backing(comptime T: type) type {
    return switch (@typeInfo(T)) {
        .@"union" => |info| info.tag_type.?,
        else => T,
    };
}

pub fn tagSize(comptime T: type) usize {
    switch (@typeInfo(T)) {
        .@"union" => |info| return @sizeOf(info.tag_type.?),
        else => return 0,
    }
}

pub fn eachByIndex(comptime f: anytype) usize {
    const params = @typeInfo(@TypeOf(f)).@"fn".params;
    var n: usize = 0;
    inline for (0..params.len) |i| {
        const P = params[i].type.?;
        n += @sizeOf(P);
    }
    return n;
}
