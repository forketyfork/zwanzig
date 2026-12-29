const std = @import("std");

const Holder = struct {
    local: []u8,
    safe: []u8,

    fn reset(self: *Holder, input: []u8) void {
        self.safe = input;
    }
};

const Outer = struct { inner: Holder, tag: u8 };

fn stackFieldRead(input: []u8) []u8 {
    var buf: [4]u8 = undefined;
    const h = Holder{ .local = buf[0..], .safe = input };
    return h.local;
}

fn fieldAssignedStackSlice(input: []u8) Holder {
    var buf: [4]u8 = undefined;
    var h = Holder{ .local = input, .safe = input };
    h.safe = buf[0..];
    return h;
}

fn fieldAssignedStackSliceRead(input: []u8) []u8 {
    var buf: [4]u8 = undefined;
    var h = Holder{ .local = input, .safe = input };
    h.safe = buf[0..];
    return h.safe;
}

fn nestedFieldRead(input: []u8) []u8 {
    var buf: [4]u8 = undefined;
    const o = Outer{ .inner = .{ .local = buf[0..], .safe = input }, .tag = 0 };
    return o.inner.local;
}

fn nestedFieldAssigned(input: []u8) Outer {
    var buf: [4]u8 = undefined;
    var o = Outer{ .inner = .{ .local = input, .safe = input }, .tag = 0 };
    o.inner.safe = buf[0..];
    return o;
}

fn nestedStructRead(input: []u8) Holder {
    var buf: [4]u8 = undefined;
    var o = Outer{ .inner = .{ .local = input, .safe = input }, .tag = 0 };
    o.inner.safe = buf[0..];
    return o.inner;
}

fn fieldReassignedOnOneBranch(input: []u8, flag: bool) Holder {
    var buf: [4]u8 = undefined;
    var h = Holder{ .local = buf[0..], .safe = input };
    if (flag) {
        h.local = input;
    }
    return h;
}

fn fieldTaintedInLoop(input: []u8, n: usize) []u8 {
    var buf: [4]u8 = undefined;
    var h = Holder{ .local = input, .safe = input };
    var i: usize = 0;
    while (i < n) : (i += 1) {
        h.safe = buf[0..];
    }
    return h.safe;
}

fn fieldClearedOnlyInsideLoop(inputs: []const []u8) Holder {
    var buf: [4]u8 = undefined;
    var h = Holder{ .local = buf[0..], .safe = buf[0..] };
    for (inputs) |in| {
        h.local = in;
        h.safe = in;
    }
    return h;
}

fn taintedStructPassedToThread(input: []u8) !void {
    var buf: [4]u8 = undefined;
    var h = Holder{ .local = input, .safe = input };
    h.safe = buf[0..];
    const thread = try std.Thread.spawn(.{}, worker, .{h});
    thread.detach();
}

fn worker(h: Holder) void {
    _ = h;
}

fn copiedAfterTaint(input: []u8) []u8 {
    var buf: [4]u8 = undefined;
    var h = Holder{ .local = input, .safe = input };
    h.safe = buf[0..];
    const copy = h;
    return copy.safe;
}

// The address of `h` may be used to write any field, so a direct field
// assignment no longer replaces that field's origin.
fn clearedFieldOfAddressTakenStruct(input: []u8) Holder {
    var buf: [4]u8 = undefined;
    var h = Holder{ .local = buf[0..], .safe = input };
    const alias = &h;
    h.local = input;
    alias.reset(input);
    return h;
}

// A method call may take `h` by pointer, as `reset` does.
fn clearedFieldOfStructWithMethodCall(input: []u8) Holder {
    var buf: [4]u8 = undefined;
    var h = Holder{ .local = buf[0..], .safe = input };
    h.local = input;
    h.reset(input);
    return h;
}

// Array elements share one origin: writing one element's field adds to it,
// and reading any element sees it.
fn arrayElementFieldAssigned(input: []u8) []u8 {
    var buf: [4]u8 = undefined;
    var hs: [2]Holder = .{ .{ .local = input, .safe = input }, .{ .local = input, .safe = input } };
    hs[0].safe = buf[0..];
    return hs[1].safe;
}

fn arrayElementAssigned(input: []u8) [2]Holder {
    var buf: [4]u8 = undefined;
    var hs: [2]Holder = .{ .{ .local = input, .safe = input }, .{ .local = input, .safe = input } };
    hs[1] = .{ .local = buf[0..], .safe = input };
    hs[0] = .{ .local = input, .safe = input };
    return hs;
}

fn arrayFieldElementAssigned(input: []u8) []u8 {
    var buf: [4]u8 = undefined;
    var o = struct { items: [2][]u8, other: []u8 }{ .items = .{ input, input }, .other = input };
    o.items[0] = buf[0..];
    o.items[1] = input;
    return o.items[1];
}

const Counter = struct { n: u8 };

const Mixed = struct { inner: Counter, data: [4]u8, view: []u8 };

fn nestedFieldAddress(input: []u8) *u8 {
    var m = Mixed{ .inner = .{ .n = 0 }, .data = undefined, .view = input };
    return &m.inner.n;
}

fn arrayFieldElementAddress(input: []u8) *u8 {
    var m = Mixed{ .inner = .{ .n = 0 }, .data = undefined, .view = input };
    return &m.data[0];
}

const L4 = struct { ptr: []u8, other: []u8 };
const L3 = struct { l4: L4 };
const L2 = struct { l3: L3 };
const L1 = struct { l2: L2 };

// Field chains deeper than the tracked depth fold into their prefix, which
// keeps the stack origin of the deepest field.
fn fieldBelowTrackedDepth(input: []u8) []u8 {
    var buf: [4]u8 = undefined;
    var h = struct { l1: L1 }{ .l1 = .{ .l2 = .{ .l3 = .{ .l4 = .{ .ptr = input, .other = input } } } } };
    h.l1.l2.l3.l4.ptr = buf[0..];
    h.l1.l2.l3.l4.other = input;
    return h.l1.l2.l3.l4.ptr;
}

const HolderRef = struct { target: *Holder };

// `ref.target` and `other` point to the same struct, so a write through one
// pointer does not replace what the other may have stored.
fn writeThroughPointerField(other: *Holder, input: []u8) []u8 {
    var buf: [4]u8 = undefined;
    var ref = HolderRef{ .target = other };
    ref.target.local = buf[0..];
    ref.target.local = input;
    other.local = buf[0..];
    return ref.target.local;
}

fn writeThroughLocalPointer(other: *Holder, input: []u8) []u8 {
    var buf: [4]u8 = undefined;
    const ptr: *Holder = other;
    ptr.local = buf[0..];
    ptr.local = input;
    other.local = buf[0..];
    return ptr.local;
}

// EXPECT: line=17 rule=stack-escape-engine severity=error message=Stack-backed value escapes via return value
// EXPECT: line=24 rule=stack-escape-engine severity=error message=Stack-backed value escapes via return value
// EXPECT: line=31 rule=stack-escape-engine severity=error message=Stack-backed value escapes via return value
// EXPECT: line=37 rule=stack-escape-engine severity=error message=Stack-backed value escapes via return value
// EXPECT: line=44 rule=stack-escape-engine severity=error message=Stack-backed value escapes via return value
// EXPECT: line=51 rule=stack-escape-engine severity=error message=Stack-backed value escapes via return value
// EXPECT: line=60 rule=stack-escape-engine severity=error message=Stack-backed value escapes via return value
// EXPECT: line=70 rule=stack-escape-engine severity=error message=Stack-backed value escapes via return value
// EXPECT: line=80 rule=stack-escape-engine severity=error message=Stack-backed value escapes via return value
// EXPECT: line=87 rule=stack-escape-engine severity=error message=Stack-backed value escapes via thread
// EXPECT: line=100 rule=stack-escape-engine severity=error message=Stack-backed value escapes via return value
// EXPECT: line=111 rule=stack-escape-engine severity=error message=Stack-backed value escapes via return value
// EXPECT: line=120 rule=stack-escape-engine severity=error message=Stack-backed value escapes via return value
// EXPECT: line=129 rule=stack-escape-engine severity=error message=Stack-backed value escapes via return value
// EXPECT: line=137 rule=stack-escape-engine severity=error message=Stack-backed value escapes via return value
// EXPECT: line=145 rule=stack-escape-engine severity=error message=Stack-backed value escapes via return value
// EXPECT: line=154 rule=stack-escape-engine severity=error message=Stack-backed value escapes via return value
// EXPECT: line=159 rule=stack-escape-engine severity=error message=Stack-backed value escapes via return value
// EXPECT: line=174 rule=stack-escape-engine severity=error message=Stack-backed value escapes via return value
// EXPECT: line=187 rule=stack-escape-engine severity=error message=Stack-backed value escapes via return value
// EXPECT: line=196 rule=stack-escape-engine severity=error message=Stack-backed value escapes via return value
// EXPECT: line=186 rule=stack-escape-engine severity=error message=Stack-backed value escapes via store through a pointer
// EXPECT: line=195 rule=stack-escape-engine severity=error message=Stack-backed value escapes via store through a pointer
