// EXPECT: none
// A local `const` whose initializer names no runtime value is known at compile time, so the
// compiler stores it in the global constant data section and its address outlives the frame.

const Cfg = struct { a: u32, b: [2]u32 };

const cfg: Cfg = .{ .a = 1, .b = .{ 2, 3 } };

const Guid = struct { a: u32 };

const Holder = struct { guid: Guid };

const default_holder = Holder{ .guid = .{ .a = 3 } };

const DefaultHolder = default_holder;

fn makeArr(n: u8) [3]u8 {
    return .{ n, n, n };
}

fn encode(comptime s: []const u8) [s.len]u8 {
    return s[0..s.len].*;
}

fn comptimeBlock() *const [3]u8 {
    const x = comptime blk: {
        var a: [3]u8 = undefined;
        a[0] = 1;
        a[1] = 2;
        a[2] = 3;
        break :blk a;
    };
    return &x;
}

fn comptimeCall(comptime s: []const u8) []const u8 {
    const tmp = comptime encode(s);
    return &tmp;
}

fn comptimeCallField() *const u8 {
    const x = comptime makeArr(4);
    return &x[1];
}

fn copyOfComptimeParameter(comptime a: [3]u8) *const [3]u8 {
    const x = a;
    return &x;
}

fn arithmeticOnComptimeParameter(comptime n: u32) *const u32 {
    const x = n + 1;
    return &x;
}

fn derefOfComptimeSlice(comptime s: []const u8) *const [s.len]u8 {
    const x = s[0..s.len].*;
    return &x;
}

inline fn splatOfComptimeParameters(comptime n: usize, comptime str: []const u8) []const u8 {
    const buf: [n][str.len]u8 = @splat(str[0..str.len].*);
    return @ptrCast(&buf);
}

fn sliceOfComptimeConst(comptime n: u8) []const u8 {
    const x = [_]u8{ n, n };
    return x[0..];
}

fn undefinedConst() *const [4]u8 {
    const x: [4]u8 = undefined;
    return &x;
}

fn fieldOfFileScopeConst() *const [2]u32 {
    const x = cfg.b;
    return &x;
}

fn copyOfFileScopeValue() *const Guid {
    const h = DefaultHolder;
    return &h.guid;
}

fn sizeOfType(comptime T: type) *const usize {
    const x: usize = @sizeOf(T);
    return &x;
}

fn structOfComptimeParameter(comptime n: u32) *const Cfg {
    const x: Cfg = .{ .a = n, .b = .{ n, n } };
    return &x;
}

fn ifOnComptimeFlag(comptime flag: bool) *const u32 {
    const x: u32 = if (flag) 1 else 2;
    return &x;
}

fn chainOfConsts(comptime n: u32) *const u32 {
    const a = n * 2;
    const b = a + 1;
    return &b;
}

fn labeledBlockOfConsts() *const u32 {
    const x = blk: {
        const y: u32 = 5;
        break :blk y;
    };
    return &x;
}
