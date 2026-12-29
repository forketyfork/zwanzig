// EXPECT: none
const std = @import("std");

const Node = struct { base: u32, next: ?*Node = null };

const Holder = struct {
    p: ?*u32 = null,
    count: usize = 0,
    buf: [8]u8 = undefined,
    view: []u8 = &.{},
    items: std.ArrayList(*u32) = .empty,

    fn use(self: *Holder) void {
        _ = self;
    }

    fn scopedWithDefer(self: *Holder) void {
        var x: u32 = 3;
        self.p = &x;
        defer self.p = null;
        self.use();
    }

    fn scopedSaveRestore(self: *Holder) void {
        var x: u32 = 3;
        const saved = self.p;
        defer self.p = saved;
        self.p = &x;
        self.use();
    }

    fn clearedBeforeReturn(self: *Holder, flag: bool) void {
        var x: u32 = 3;
        self.p = &x;
        if (flag) {
            self.use();
            self.p = null;
            return;
        }
        self.p = null;
    }

    fn wholeValueReplaced(self: *Holder) void {
        var x: u32 = 3;
        self.p = &x;
        self.use();
        self.* = .{};
    }

    fn pointsIntoItself(self: *Holder) void {
        self.view = self.buf[0..4];
    }

    fn scalarCopies(self: *Holder) void {
        var local: [4]u8 = .{ 1, 2, 3, 4 };
        const view = local[0..2];
        self.count = view.len;
        self.buf[0] = view[1];
    }

    fn scopedPush(self: *Holder, gpa: std.mem.Allocator) !void {
        var x: u32 = 3;
        try self.items.append(gpa, &x);
        defer _ = self.items.pop();
        self.use();
    }

    fn pushThenClear(self: *Holder, gpa: std.mem.Allocator) !void {
        var x: u32 = 3;
        try self.items.append(gpa, &x);
        self.use();
        self.items.clearRetainingCapacity();
    }
};

fn storeIntoLocal() void {
    var n: Node = .{ .base = 1 };
    var head: ?*Node = null;
    head = &n;
    var holder: Holder = .{};
    var x: u32 = 3;
    holder.p = &x;
    holder.use();
}

fn storeThroughPointerToLocal() void {
    var n: Node = .{ .base = 1 };
    var head: ?*Node = null;
    const out = &head;
    out.* = &n;
}

fn localContainer(gpa: std.mem.Allocator) !usize {
    var x: u32 = 3;
    var list: std.ArrayList(*u32) = .empty;
    defer list.deinit(gpa);
    try list.append(gpa, &x);
    const borrowed = &list;
    try borrowed.append(gpa, &x);
    return list.items.len;
}

fn valueCopies(out: *Node, numbers: *std.ArrayList(u32), gpa: std.mem.Allocator) !void {
    var n: Node = .{ .base = 1 };
    n.base += 1;
    out.* = n;
    var x: u32 = 3;
    x += 1;
    try numbers.append(gpa, x);
}

fn copiedElements(bytes: *std.ArrayList(u8), gpa: std.mem.Allocator) !void {
    var buf: [4]u8 = .{ 1, 2, 3, 4 };
    try bytes.appendSlice(gpa, &buf);
}

const table = [_]u32{ 1, 2, 3 };
var global: *const u32 = &table[0];
var names: std.ArrayList([]const u8) = .empty;

fn staticData(out: *[]const u8, gpa: std.mem.Allocator) !void {
    out.* = "static";
    global = &table[1];
    try names.append(gpa, "static");
    const fixed = [_]u8{ 1, 2, 3 };
    out.* = &fixed;
}

fn heapData(out: *[]u8, gpa: std.mem.Allocator) !void {
    out.* = try gpa.alloc(u8, 4);
}

var current: ?*u32 = null;

fn scopedGlobal() void {
    var x: u32 = 3;
    current = &x;
    defer current = null;
    x += 1;
}

const Mode = enum { expand, keep };

fn restoredByConditionalDefer(argv: [*]?[*:0]const u8, mode: Mode) void {
    var path_buf: [16:0]u8 = undefined;
    const saved = argv[0];
    defer switch (mode) {
        .expand => argv[0] = saved,
        .keep => {},
    };
    switch (mode) {
        .expand => argv[0] = path_buf[0..4 :0].ptr,
        .keep => {},
    }
}
