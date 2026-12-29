const std = @import("std");

fn intoList(list: *std.ArrayList(*u32), gpa: std.mem.Allocator) !void {
    var x: u32 = 3;
    try list.append(gpa, &x);
}

fn intoManagedList(list: *std.array_list.Managed(*u32)) !void {
    var x: u32 = 3;
    try list.append(&x);
}

fn insertIntoList(list: *std.ArrayListUnmanaged([]const u8), gpa: std.mem.Allocator) void {
    var buf: [4]u8 = .{ 1, 2, 3, 4 };
    list.insert(gpa, 0, buf[0..]) catch {};
}

fn intoMapValue(map: *std.AutoHashMap(u32, *u32)) !void {
    var x: u32 = 3;
    try map.put(1, &x);
}

fn intoMapKey(map: *std.StringHashMapUnmanaged(u32), gpa: std.mem.Allocator) !void {
    var key: [4]u8 = .{ 'a', 'b', 'c', 'd' };
    try map.putNoClobber(gpa, &key, 1);
}

const Pointers = std.ArrayList(*u32);

const Owner = struct {
    items: Pointers = .empty,
    queue: std.Deque(*u32) = .empty,

    fn add(self: *Owner, gpa: std.mem.Allocator) !void {
        var x: u32 = 3;
        try self.items.append(gpa, &x);
    }

    fn addReserved(self: *Owner) void {
        var x: u32 = 3;
        self.items.appendAssumeCapacity(&x);
    }

    fn enqueue(self: *Owner, gpa: std.mem.Allocator) !void {
        var x: u32 = 3;
        try self.queue.pushBack(gpa, &x);
    }

    fn popOnOneBranchOnly(self: *Owner, gpa: std.mem.Allocator, flag: bool) !void {
        var x: u32 = 3;
        try self.items.append(gpa, &x);
        if (flag) _ = self.items.pop();
    }
};

var registry: std.ArrayList(*u32) = .empty;

fn intoGlobalList(gpa: std.mem.Allocator) !void {
    var x: u32 = 3;
    try registry.append(gpa, &x);
}

// EXPECT: line=5 rule=stack-escape-engine severity=error message=Stack-backed value escapes via receiver
// EXPECT: line=10 rule=stack-escape-engine severity=error message=Stack-backed value escapes via receiver
// EXPECT: line=15 rule=stack-escape-engine severity=error message=Stack-backed value escapes via receiver
// EXPECT: line=20 rule=stack-escape-engine severity=error message=Stack-backed value escapes via receiver
// EXPECT: line=25 rule=stack-escape-engine severity=error message=Stack-backed value escapes via receiver
// EXPECT: line=36 rule=stack-escape-engine severity=error message=Stack-backed value escapes via receiver
// EXPECT: line=41 rule=stack-escape-engine severity=error message=Stack-backed value escapes via receiver
// EXPECT: line=46 rule=stack-escape-engine severity=error message=Stack-backed value escapes via receiver
// EXPECT: line=51 rule=stack-escape-engine severity=error message=Stack-backed value escapes via receiver
// EXPECT: line=60 rule=stack-escape-engine severity=error message=Stack-backed value escapes via receiver
