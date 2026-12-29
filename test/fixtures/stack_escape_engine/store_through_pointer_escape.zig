const Node = struct { base: u32, next: ?*Node = null };

fn outParam(out: *?*Node) void {
    var n: Node = .{ .base = 1 };
    out.* = &n;
}

const Holder = struct {
    p: *u32 = undefined,
    slots: [2]*u32 = undefined,
    inner: Inner = .{},

    const Inner = struct { view: []u8 = &.{} };

    fn set(self: *Holder) void {
        var x: u32 = 3;
        self.p = &x;
    }

    fn setElement(self: *Holder, i: usize) void {
        var x: u32 = 3;
        self.slots[i] = &x;
    }

    fn setNestedSlice(self: *Holder) void {
        var buf: [8]u8 = undefined;
        self.inner.view = buf[0..4];
    }

    fn setWholeStruct(self: *Holder) void {
        var buf: [8]u8 = undefined;
        self.inner = .{ .view = &buf };
    }

    fn setThroughAlias(self: *Holder) void {
        var x: u32 = 3;
        const inner_p = &self.p;
        inner_p.* = &x;
    }

    fn setTrackedPointer(self: *Holder) void {
        var x: u32 = 3;
        const p = &x;
        self.p = p;
    }

    fn setOnOneBranch(self: *Holder, flag: bool, other: *u32) void {
        var x: u32 = 3;
        self.p = other;
        if (flag) self.p = &x;
    }

    fn resetOnOneBranchOnly(self: *Holder, flag: bool, other: *u32) void {
        var x: u32 = 3;
        self.p = &x;
        if (flag) self.p = other;
    }
};

fn sliceElement(out: []*u32) void {
    var x: u32 = 3;
    out[0] = &x;
}

fn throughCast(ctx: *anyopaque) void {
    var x: u32 = 3;
    const holder: *Holder = @ptrCast(@alignCast(ctx));
    holder.p = &x;
}

// EXPECT: line=5 rule=stack-escape-engine severity=error message=Stack-backed value escapes via store through a pointer
// EXPECT: line=17 rule=stack-escape-engine severity=error message=Stack-backed value escapes via store through a pointer
// EXPECT: line=22 rule=stack-escape-engine severity=error message=Stack-backed value escapes via store through a pointer
// EXPECT: line=27 rule=stack-escape-engine severity=error message=Stack-backed value escapes via store through a pointer
// EXPECT: line=32 rule=stack-escape-engine severity=error message=Stack-backed value escapes via store through a pointer
// EXPECT: line=38 rule=stack-escape-engine severity=error message=Stack-backed value escapes via store through a pointer
// EXPECT: line=44 rule=stack-escape-engine severity=error message=Stack-backed value escapes via store through a pointer
// EXPECT: line=50 rule=stack-escape-engine severity=error message=Stack-backed value escapes via store through a pointer
// EXPECT: line=55 rule=stack-escape-engine severity=error message=Stack-backed value escapes via store through a pointer
// EXPECT: line=62 rule=stack-escape-engine severity=error message=Stack-backed value escapes via store through a pointer
// EXPECT: line=68 rule=stack-escape-engine severity=error message=Stack-backed value escapes via store through a pointer
