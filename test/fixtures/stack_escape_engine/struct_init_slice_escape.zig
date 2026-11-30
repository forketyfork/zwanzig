const View = struct {
    view: []u8,
    len: usize,
};

const Ref = struct {
    ptr: *[4]u8,
};

fn inlineSlice() View {
    var buf: [4]u8 = undefined;
    return .{ .view = buf[0..], .len = 4 };
}

fn typedSlice() View {
    var buf: [4]u8 = undefined;
    return View{ .view = buf[0..], .len = 4 };
}

fn viaLocalStruct() View {
    var buf: [4]u8 = undefined;
    const out = View{ .view = buf[0..], .len = 4 };
    return out;
}

fn addressInStruct() Ref {
    var buf: [4]u8 = undefined;
    return .{ .ptr = &buf };
}

fn pointerFieldRead() []u8 {
    var buf: [4]u8 = undefined;
    const held = View{ .view = buf[0..], .len = 4 };
    return held.view;
}

// EXPECT: line=12 rule=stack-escape-engine severity=error message=Stack-backed value escapes via return value
// EXPECT: line=17 rule=stack-escape-engine severity=error message=Stack-backed value escapes via return value
// EXPECT: line=23 rule=stack-escape-engine severity=error message=Stack-backed value escapes via return value
// EXPECT: line=28 rule=stack-escape-engine severity=error message=Stack-backed value escapes via return value
// EXPECT: line=34 rule=stack-escape-engine severity=error message=Stack-backed value escapes via return value
