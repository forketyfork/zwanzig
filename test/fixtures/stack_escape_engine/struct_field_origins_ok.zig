const std = @import("std");

const Holder = struct { local: []u8, safe: []u8 };

const Outer = struct { inner: Holder, tag: u8 };

fn siblingFieldRead(input: []u8) []u8 {
    var buf: [4]u8 = undefined;
    const h = Holder{ .local = buf[0..], .safe = input };
    return h.safe;
}

fn fieldReassignedBeforeReturn(input: []u8) Holder {
    var buf: [4]u8 = undefined;
    var h = Holder{ .local = buf[0..], .safe = input };
    h.local = input;
    return h;
}

fn fieldReassignedOnEveryBranch(input: []u8, other: []u8, flag: bool) Holder {
    var buf: [4]u8 = undefined;
    var h = Holder{ .local = buf[0..], .safe = input };
    if (flag) {
        h.local = input;
    } else {
        h.local = other;
    }
    return h;
}

fn fieldSetFromUndefined(input: []u8) []u8 {
    var buf: [4]u8 = undefined;
    var h: Holder = undefined;
    h.local = buf[0..];
    h.safe = input;
    return h.safe;
}

fn nestedSiblingRead(input: []u8) []u8 {
    var buf: [4]u8 = undefined;
    const o = Outer{ .inner = .{ .local = buf[0..], .safe = input }, .tag = 0 };
    return o.inner.safe;
}

fn nestedFieldReassigned(input: []u8) Outer {
    var buf: [4]u8 = undefined;
    var o = Outer{ .inner = .{ .local = buf[0..], .safe = input }, .tag = 0 };
    o.inner.local = input;
    return o;
}

fn nestedStructReplaced(input: []u8) Outer {
    var buf: [4]u8 = undefined;
    var o = Outer{ .inner = .{ .local = buf[0..], .safe = input }, .tag = 0 };
    o.inner = .{ .local = input, .safe = input };
    return o;
}

fn copiedStructKeepsFieldOrigins(input: []u8) []u8 {
    var buf: [4]u8 = undefined;
    const h = Holder{ .local = buf[0..], .safe = input };
    const copy = h;
    return copy.safe;
}

fn innerStructCopied(input: []u8) Holder {
    var buf: [4]u8 = undefined;
    var o = Outer{ .inner = .{ .local = buf[0..], .safe = input }, .tag = 0 };
    o.inner.local = input;
    const inner = o.inner;
    return inner;
}

fn wholeStructReassigned(input: []u8) Holder {
    var buf: [4]u8 = undefined;
    var h = Holder{ .local = buf[0..], .safe = input };
    h = .{ .local = input, .safe = input };
    return h;
}

fn clearedStructPassedToThread(input: []u8) !void {
    var buf: [4]u8 = undefined;
    var h = Holder{ .local = buf[0..], .safe = input };
    h.local = input;
    const thread = try std.Thread.spawn(.{}, worker, .{h});
    thread.detach();
}

fn worker(h: Holder) void {
    _ = h;
}

const Entry = struct { value: u32 };

const Link = struct { entry: *Entry };

// The element writes join into `links`; they must see `entries` as heap-backed
// already on the first pass through the loop.
fn heapElementAddressStoredInLoop(allocator: std.mem.Allocator, n: usize) !struct { links: []Link, entries: []Entry } {
    const links = try allocator.alloc(Link, n);
    const entries = try allocator.alloc(Entry, n);
    var i: usize = 0;
    while (i < n) : (i += 1) {
        links[i].entry = &entries[i];
    }
    return .{ .links = links, .entries = entries };
}

// EXPECT: none
