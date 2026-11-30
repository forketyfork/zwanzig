// Locals that hold values, not types, even when they are named like types or are picked by an
// `if` or `switch`: the address of their field is still in the frame.

const Guid = struct { a: u32 };

const Holder = struct { guid: Guid };

fn typeNamedValue(n: u32) *const Guid {
    const Interface = Holder{ .guid = .{ .a = n } };
    return &Interface.guid;
}

fn ifOverValues(flag: bool) *const Guid {
    const h = if (flag) Holder{ .guid = .{ .a = 1 } } else Holder{ .guid = .{ .a = 2 } };
    return &h.guid;
}

fn switchOverValues(n: u8) *const Guid {
    const h = switch (n) {
        0 => Holder{ .guid = .{ .a = 0 } },
        else => Holder{ .guid = .{ .a = 1 } },
    };
    return &h.guid;
}

fn varInitializedWithType(comptime P: type) *const Guid {
    var h: Holder = .{ .guid = .{ .a = @sizeOf(P) } };
    _ = &h;
    return &h.guid;
}

const default_holder = Holder{ .guid = .{ .a = 3 } };

const DefaultHolder = default_holder;

fn copyOfFileScopeValue() *const Guid {
    const h = DefaultHolder;
    return &h.guid;
}

// EXPECT: line=10 rule=stack-escape-engine severity=error message=Stack-backed value escapes via return value
// EXPECT: line=15 rule=stack-escape-engine severity=error message=Stack-backed value escapes via return value
// EXPECT: line=23 rule=stack-escape-engine severity=error message=Stack-backed value escapes via return value
// EXPECT: line=29 rule=stack-escape-engine severity=error message=Stack-backed value escapes via return value
// EXPECT: line=38 rule=stack-escape-engine severity=error message=Stack-backed value escapes via return value
