const Wrapper = struct {
    data: [4]u8,
};

fn addrOfArray() *[4]u8 {
    var buf: [4]u8 = undefined;
    return &buf;
}

fn sliceOfArray() []u8 {
    var buf: [4]u8 = undefined;
    return buf[0..];
}

fn sliceViaLocal() []u8 {
    var buf: [4]u8 = undefined;
    const view = buf[1..3];
    return view;
}

fn pointerViaLocal() *[4]u8 {
    var buf: [4]u8 = undefined;
    const ptr = &buf;
    return ptr;
}

fn nestedRowSlice() []u8 {
    var grid: [2][4]u8 = undefined;
    return grid[1][0..];
}

fn structFieldSlice() []u8 {
    var w = Wrapper{ .data = .{ 1, 2, 3, 4 } };
    return w.data[0..];
}

fn structFieldAddress() *[4]u8 {
    var w = Wrapper{ .data = undefined };
    return &w.data;
}

// EXPECT: line=7 rule=stack-escape-engine severity=error message=Stack-backed value escapes via return value
// EXPECT: line=12 rule=stack-escape-engine severity=error message=Stack-backed value escapes via return value
// EXPECT: line=18 rule=stack-escape-engine severity=error message=Stack-backed value escapes via return value
// EXPECT: line=24 rule=stack-escape-engine severity=error message=Stack-backed value escapes via return value
// EXPECT: line=29 rule=stack-escape-engine severity=error message=Stack-backed value escapes via return value
// EXPECT: line=34 rule=stack-escape-engine severity=error message=Stack-backed value escapes via return value
// EXPECT: line=39 rule=stack-escape-engine severity=error message=Stack-backed value escapes via return value
