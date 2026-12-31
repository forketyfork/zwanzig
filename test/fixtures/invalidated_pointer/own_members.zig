const std = @import("std");
const Allocator = std.mem.Allocator;
const Holder = struct { ptr: *u32, len: *u32 };
const Walker = struct {
    current: ?*u32,
    fn next(self: *Walker) ?*u32 {
        return self.current;
    }
};

// `ptr` and `next` are members of the program's own type. The pointers in them lead elsewhere.
fn fieldNamedPtr(gpa: Allocator, list: *std.ArrayList(Holder)) !void {
    const holder = &list.items[0];
    const value = holder.ptr;
    try list.append(gpa, holder.*);
    value.* = 1;
}

fn methodNamedNext(gpa: Allocator, stack: *std.ArrayList(Walker)) !void {
    const top = &stack.items[0];
    const child = top.next() orelse return;
    try stack.append(gpa, .{ .current = null });
    child.* = 2;
}

fn readThroughStale(gpa: Allocator, list: *std.ArrayList(Holder)) !*u32 {
    const holder = &list.items[0];
    try list.append(gpa, undefined);
    return holder.ptr;
}

fn lengthThroughStale(gpa: Allocator, list: *std.ArrayList(Holder)) !*u32 {
    const holder = &list.items[0];
    try list.append(gpa, undefined);
    const length = holder.len;
    return length;
}

// EXPECT: line=29 rule=invalidated-pointer severity=warning confidence=definite message=can have moved
// EXPECT: line=35 rule=invalidated-pointer severity=warning confidence=definite message=can have moved
