var global: *u32 = undefined;
var slots: [2]*u32 = undefined;

const State = struct { current: ?*u32 = null };
var state: State = .{};

fn intoGlobal() void {
    var x: u32 = 3;
    global = &x;
}

fn intoGlobalElement(i: usize) void {
    var x: u32 = 3;
    slots[i] = &x;
}

fn intoGlobalField() void {
    var x: u32 = 3;
    state.current = &x;
}

const Registry = struct {
    var last: []const u8 = "";

    fn remember() void {
        var buf: [4]u8 = .{ 1, 2, 3, 4 };
        last = buf[0..];
    }
};

fn intoContainerVar() void {
    var buf: [4]u8 = .{ 1, 2, 3, 4 };
    Registry.last = &buf;
}

// EXPECT: line=9 rule=stack-escape-engine severity=error message=Stack-backed value escapes via global
// EXPECT: line=14 rule=stack-escape-engine severity=error message=Stack-backed value escapes via global
// EXPECT: line=19 rule=stack-escape-engine severity=error message=Stack-backed value escapes via global
// EXPECT: line=27 rule=stack-escape-engine severity=error message=Stack-backed value escapes via global
// EXPECT: line=33 rule=stack-escape-engine severity=error message=Stack-backed value escapes via global
