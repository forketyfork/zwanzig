const Holder = struct { local: []u8, safe: []u8 };

const Pair = struct { a: []u8, b: []u8 };

const Overlay = extern union { a: *u8, b: *u8 };

const Item = struct { n: u8 };

const Items = struct { items: [2]Item };

const Slots = struct { items: [1][]u8 };

// Swapping two fields in a loop moves their stack origins around; the analysis must still
// settle and report.
fn fieldsSwappedInLoop(n: usize, input: []u8) []u8 {
    var buf1: [4]u8 = undefined;
    var buf2: [4]u8 = undefined;
    var h: Pair = .{ .a = input, .b = input };
    var i: usize = 0;
    while (i < n) : (i += 1) {
        if (i % 2 == 0) {
            const tmp = h.a;
            h.a = h.b;
            h.b = tmp;
        } else {
            h.a = buf1[0..];
            h.b = buf2[0..];
        }
    }
    return h.a;
}

fn varsSwappedInLoop(n: usize, input: []u8) []u8 {
    var buf1: [4]u8 = undefined;
    var buf2: [4]u8 = undefined;
    var a: []u8 = input;
    var b: []u8 = input;
    var i: usize = 0;
    while (i < n) : (i += 1) {
        if (i % 2 == 0) {
            const tmp = a;
            a = b;
            b = tmp;
        } else {
            a = buf1[0..];
            b = buf2[0..];
        }
    }
    return a;
}

// `zig fmt` rewrites `h.@"local"` to `h.local`; keep this file unformatted so both spellings meet.
fn quotedFieldRead(input: []u8) []u8 {
    var buf: [4]u8 = undefined;
    const h: Holder = .{ .local = buf[0..], .safe = input };
    return h.@"local";
}

fn quotedFieldWrite(input: []u8) []u8 {
    var buf: [4]u8 = undefined;
    var h: Holder = .{ .local = input, .safe = input };
    h.@"local" = buf[0..];
    return h.local;
}

fn writeThroughExplicitDeref(p: *Holder) []u8 {
    var buf: [4]u8 = undefined;
    p.*.safe = buf[0..];
    return p.*.safe;
}

fn unionMemberAlias() *u8 {
    var local: u8 = 0;
    const u = Overlay{ .a = &local };
    return u.b;
}

fn unionMemberWrite(input: *u8) *u8 {
    var local: u8 = 0;
    var u = Overlay{ .a = input };
    u.a = &local;
    return u.b;
}

// `alias` shares `h.items`, so replacing `h.items` cannot be taken to drop the old origin.
fn slicedFieldAlias(input: []u8) Slots {
    var buf: [4]u8 = undefined;
    var h: Slots = .{ .items = .{buf[0..]} };
    const alias = h.items[0..];
    h.items = .{input};
    alias[0] = buf[0..];
    return h;
}

fn anonymousNestedFieldAddress() *u8 {
    var buf: [4]u8 = undefined;
    var h = .{ .inner = .{ .n = @as(u8, 0) }, .view = buf[0..] };
    _ = &h;
    return &h.inner.n;
}

fn anonymousNestedFieldAddressOnly() *u8 {
    var h = .{ .inner = .{ .n = @as(u8, 0) } };
    _ = &h;
    return &h.inner.n;
}

fn arrayElementFieldAddress() *u8 {
    var h: Items = .{ .items = .{ .{ .n = 0 }, .{ .n = 1 } } };
    return &h.items[0].n;
}

fn localArrayElementFieldAddress() *u8 {
    var items: [2]Item = .{ .{ .n = 0 }, .{ .n = 1 } };
    return &items[0].n;
}

// EXPECT: line=30 rule=stack-escape-engine severity=error message=Stack-backed value escapes via return value
// EXPECT: line=49 rule=stack-escape-engine severity=error message=Stack-backed value escapes via return value
// EXPECT: line=56 rule=stack-escape-engine severity=error message=Stack-backed value escapes via return value
// EXPECT: line=63 rule=stack-escape-engine severity=error message=Stack-backed value escapes via return value
// EXPECT: line=68 rule=stack-escape-engine severity=error message=Stack-backed value escapes via store through a pointer
// EXPECT: line=69 rule=stack-escape-engine severity=error message=Stack-backed value escapes via return value
// EXPECT: line=75 rule=stack-escape-engine severity=error message=Stack-backed value escapes via return value
// EXPECT: line=82 rule=stack-escape-engine severity=error message=Stack-backed value escapes via return value
// EXPECT: line=92 rule=stack-escape-engine severity=error message=Stack-backed value escapes via return value
// EXPECT: line=99 rule=stack-escape-engine severity=error message=Stack-backed value escapes via return value
// EXPECT: line=105 rule=stack-escape-engine severity=error message=Stack-backed value escapes via return value
// EXPECT: line=110 rule=stack-escape-engine severity=error message=Stack-backed value escapes via return value
// EXPECT: line=115 rule=stack-escape-engine severity=error message=Stack-backed value escapes via return value
