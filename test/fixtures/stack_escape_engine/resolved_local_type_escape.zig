// Locals that hold a struct or an array by value, resolved through the same declarations as
// `resolved_local_type_ok.zig`: the address of a field or element is in the frame.
const std = @import("std");

const Conn = struct { id: u32 };

pub const Connection = struct {
    pub const Plain = struct {
        connection: Conn,

        fn init(id: u32) Plain {
            return .{ .connection = .{ .id = id } };
        }

        fn parse(id: u32) error{Invalid}!Plain {
            if (id == 0) return error.Invalid;
            return .{ .connection = .{ .id = id } };
        }
    };
};

fn makeArray(n: u8) [4]u8 {
    return @splat(n);
}

fn fieldOfNestedTypeValue(id: u32) *const Conn {
    const plain = Connection.Plain.init(id);
    return &plain.connection;
}

fn fieldOfCatchValue(id: u32) *const Conn {
    const plain = Connection.Plain.parse(id) catch unreachable;
    return &plain.connection;
}

fn elementOfFileScopeArray(n: u8) *const u8 {
    const bytes = makeArray(n);
    return &bytes[1];
}

fn elementOfAsArray(n: u8) *const u8 {
    const bytes = @as([2]u8, .{ n, n });
    return &bytes[0];
}

fn fieldOfOtherFileValue(gpa: std.mem.Allocator) *const []u8 {
    const list = std.ArrayList(u8).initCapacity(gpa, 4) catch unreachable;
    return &list.items;
}

const other = @import("other.zig");

fn getArray() error{Oops}!*const [4]u8 {
    return error.Oops;
}

fn @"make-array"(n: u8) [4]u8 {
    return @splat(n);
}

fn lenOfCatchSliceFallback(fallback: []const u8) *const usize {
    const bytes = getArray() catch fallback;
    return &bytes.len;
}

fn elementOfQuotedNameArray(n: u8) *const u8 {
    const bytes = @"make-array"(n);
    return &bytes[0];
}

fn elementOfCatchArrayFallback() *const u8 {
    const bytes = other.makeArray() catch @as([4]u8, @splat(0));
    return &bytes[0];
}

fn lenOfCatchSwitchFallback(fallback: []const u8) *const usize {
    const bytes = getArray() catch |err| switch (err) {
        error.Oops => fallback,
    };
    return &bytes.len;
}

// EXPECT: line=28 rule=stack-escape-engine severity=error message=Stack-backed value escapes via return value
// EXPECT: line=33 rule=stack-escape-engine severity=error message=Stack-backed value escapes via return value
// EXPECT: line=38 rule=stack-escape-engine severity=error message=Stack-backed value escapes via return value
// EXPECT: line=43 rule=stack-escape-engine severity=error message=Stack-backed value escapes via return value
// EXPECT: line=48 rule=stack-escape-engine severity=error message=Stack-backed value escapes via return value
// EXPECT: line=63 rule=stack-escape-engine severity=error message=Stack-backed value escapes via return value
// EXPECT: line=68 rule=stack-escape-engine severity=error message=Stack-backed value escapes via return value
// EXPECT: line=73 rule=stack-escape-engine severity=error message=Stack-backed value escapes via return value
// EXPECT: line=80 rule=stack-escape-engine severity=error message=Stack-backed value escapes via return value
