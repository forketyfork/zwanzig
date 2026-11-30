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

fn sliceHeaderFieldAddress(input: []u8) *usize {
    var view: []u8 = input;
    return &view.len;
}

fn readsSliceElement(input: []u8) u8 {
    const buf: []u8 = input;
    return buf[0];
}

fn arrayDeclaredLikeEarlierSlice(n: u8) *u8 {
    var buf = [_]u8{ n, n };
    return &buf[0];
}

// EXPECT: line=12 rule=stack-escape-engine severity=error message=Stack-backed value escapes via return value
// EXPECT: line=17 rule=stack-escape-engine severity=error message=Stack-backed value escapes via return value
// EXPECT: line=23 rule=stack-escape-engine severity=error message=Stack-backed value escapes via return value
// EXPECT: line=28 rule=stack-escape-engine severity=error message=Stack-backed value escapes via return value
// EXPECT: line=34 rule=stack-escape-engine severity=error message=Stack-backed value escapes via return value
// EXPECT: line=39 rule=stack-escape-engine severity=error message=Stack-backed value escapes via return value
// EXPECT: line=49 rule=stack-escape-engine severity=error message=Stack-backed value escapes via return value
