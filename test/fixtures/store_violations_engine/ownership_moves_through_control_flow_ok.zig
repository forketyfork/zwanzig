const std = @import("std");
const posix = std.posix;
const Allocator = std.mem.Allocator;
// zwanzig-disable: unused-decl, swallowed-error, empty-catch-engine

const Node = struct {
    v: usize,
    name: []u8,
};

const Holder = struct {
    b: []u8,

    fn deinit(self: Holder, allocator: Allocator) void {
        allocator.free(self.b);
    }
};

fn wrap(b: []u8) ?Holder {
    return .{ .b = b };
}

fn freedThroughFieldInDefer(allocator: Allocator) !void {
    const b = try allocator.alloc(u8, 4);
    const holder: Holder = .{ .b = b };
    defer allocator.free(holder.b);
}

fn breakWithLabelOfSwitch(allocator: Allocator, c: u8) !*u64 {
    const p = try allocator.create(u64);
    return sw: switch (c) {
        0 => continue :sw 1,
        else => {
            break :sw p;
        },
    };
}

fn elseOfLoop(allocator: Allocator, xs: []const u8) !*u64 {
    const p = try allocator.create(u64);
    return for (xs) |x| {
        if (x == 1) return error.Found;
    } else p;
}

fn breakOfLoop(allocator: Allocator, xs: []const u8) !?*u64 {
    const p = try allocator.create(u64);
    return while (true) {
        if (xs.len == 1) break p;
    };
}

fn breakAsArm(allocator: Allocator, c: bool, d: *u64) !*u64 {
    const p = try allocator.create(u64);
    return blk: {
        break :blk if (c) d else break :blk p;
    };
}

fn partOfBuffer(allocator: Allocator) ![]u8 {
    const b = try allocator.alloc(u8, 4);
    return posix.readlink("a", b);
}

fn addressInConstant(allocator: Allocator, ring: *std.os.linux.IoUring) !void {
    const op = try allocator.create(u64);
    const user_data = @intFromPtr(op);
    _ = try ring.nop(user_data);
}

fn addressInCast(allocator: Allocator, ring: *std.os.linux.IoUring) !void {
    const op = try allocator.create(u64);
    _ = try ring.nop(@as(u64, @intFromPtr(op)));
}

fn storedAtomically(allocator: Allocator, slot: *?*u64) !void {
    const p = try allocator.create(u64);
    @atomicStore(?*u64, slot, p, .release);
}

fn resultOfFunction(allocator: Allocator) !void {
    const b = try allocator.alloc(u8, 4);
    const holder = wrap(b).?;
    holder.deinit(allocator);
}

fn capturedResult(allocator: Allocator) !void {
    const b = try allocator.alloc(u8, 4);
    if (wrap(b)) |holder| holder.deinit(allocator);
}

fn switchOnResult(allocator: Allocator, x: anytype) !void {
    const b = try allocator.alloc(u8, 4);
    switch (tagged(b)) {
        .bytes => |bytes| x.take(bytes),
        .none => {},
    }
}

const Tagged = union(enum) { bytes: []u8, none };

fn tagged(b: []u8) Tagged {
    return .{ .bytes = b };
}

const Slots = struct {
    ptrs: [8]*u8,
    slot: [16]u8,

    fn addEach(self: *Slots, b: []u8) void {
        for (b, 0..) |*x, i| self.ptrs[i] = x;
    }

    fn pushBytes(self: *Slots, holder: Holder) void {
        @memcpy(&self.slot, std.mem.asBytes(&holder));
    }
};

fn storedElementPointers(allocator: Allocator, slots: *Slots) !void {
    const b = try allocator.alloc(u8, 8);
    slots.addEach(b);
}

fn storedAsBytes(allocator: Allocator, slots: *Slots) !void {
    const b = try allocator.alloc(u8, 8);
    slots.pushBytes(.{ .b = b });
}

// CONFIG: {"use_widening": false}
// EXPECT: none
