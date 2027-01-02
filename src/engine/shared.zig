const std = @import("std");

/// A part of a program state that many states have in common. A copy of the state only counts one
/// more owner, and the first change gives the state a part of its own. Most nodes of an exploded
/// graph change one part of the state or none, so this keeps the graph of a large function small.
///
/// The states of an engine run belong to one thread, so the count is not atomic.
pub fn Shared(comptime T: type) type {
    return struct {
        const Self = @This();

        /// Null for an empty part, which needs no memory.
        box: ?*Box,
        allocator: std.mem.Allocator,

        const Box = struct {
            owners: u32,
            /// The hash of the value, once it was asked for.
            hash: ?u64,
            value: T,
        };

        /// Only for reading, so the allocator is never used.
        const empty: T = .init(std.heap.page_allocator);

        pub fn init(allocator: std.mem.Allocator) Self {
            return .{ .box = null, .allocator = allocator };
        }

        /// Takes over the value.
        pub fn initOwned(allocator: std.mem.Allocator, value: T) std.mem.Allocator.Error!Self {
            return .{ .box = try newBox(allocator, value), .allocator = allocator };
        }

        fn newBox(allocator: std.mem.Allocator, value: T) std.mem.Allocator.Error!*Box {
            const box = try allocator.create(Box);
            box.* = .{ .owners = 1, .hash = null, .value = value };
            return box;
        }

        pub fn deinit(self: *Self) void {
            const box = self.box orelse return;
            self.box = null;
            box.owners -= 1;
            if (box.owners != 0) return;
            box.value.deinit();
            self.allocator.destroy(box);
        }

        pub fn share(self: *const Self) Self {
            if (self.box) |box| box.owners += 1;
            return self.*;
        }

        pub fn get(self: *const Self) *const T {
            return if (self.box) |box| &box.value else &empty;
        }

        /// The value for a change that no other owner sees. The pointer is valid until the next copy.
        pub fn mutable(self: *Self) std.mem.Allocator.Error!*T {
            const shared = self.box orelse {
                const box = try newBox(self.allocator, .init(self.allocator));
                self.box = box;
                return &box.value;
            };
            if (shared.owners == 1) {
                shared.hash = null;
                return &shared.value;
            }
            var copy = try shared.value.clone();
            errdefer copy.deinit();
            const box = try newBox(self.allocator, copy);
            shared.owners -= 1;
            self.box = box;
            return &box.value;
        }

        pub fn isSame(self: *const Self, other: *const Self) bool {
            return self.box == other.box;
        }

        pub fn eql(self: *const Self, other: *const Self) bool {
            return self.isSame(other) or self.get().eql(other.get());
        }

        pub fn subsumes(self: *const Self, other: *const Self) bool {
            return self.isSame(other) or self.get().subsumes(other.get());
        }

        pub fn computeHash(self: *const Self) u64 {
            const box = self.box orelse return empty.computeHash();
            if (box.hash) |hash| return hash;
            const hash = box.value.computeHash();
            box.hash = hash;
            return hash;
        }
    };
}

const Numbers = struct {
    items: std.ArrayList(u8),
    allocator: std.mem.Allocator,

    fn init(allocator: std.mem.Allocator) Numbers {
        return .{ .items = .empty, .allocator = allocator };
    }

    fn deinit(self: *Numbers) void {
        self.items.deinit(self.allocator);
    }

    fn clone(self: *const Numbers) std.mem.Allocator.Error!Numbers {
        return .{ .items = try self.items.clone(self.allocator), .allocator = self.allocator };
    }

    fn add(self: *Numbers, number: u8) !void {
        try self.items.append(self.allocator, number);
    }

    fn eql(self: *const Numbers, other: *const Numbers) bool {
        return std.mem.eql(u8, self.items.items, other.items.items);
    }

    fn computeHash(self: *const Numbers) u64 {
        return std.hash.Wyhash.hash(0, self.items.items);
    }
};

test "a change is not seen by the other owners" {
    const testing = std.testing;
    var first: Shared(Numbers) = .init(testing.allocator);
    defer first.deinit();
    try (try first.mutable()).add(1);

    var second = first.share();
    defer second.deinit();
    try testing.expect(first.isSame(&second));

    try (try second.mutable()).add(2);
    try testing.expectEqualSlices(u8, &.{1}, first.get().items.items);
    try testing.expectEqualSlices(u8, &.{ 1, 2 }, second.get().items.items);
    try testing.expect(!first.eql(&second));
}

test "the last owner changes the value in place, and the hash follows" {
    const testing = std.testing;
    var first: Shared(Numbers) = .init(testing.allocator);
    defer first.deinit();
    try (try first.mutable()).add(1);
    {
        var second = first.share();
        second.deinit();
    }
    const box = first.box;
    const hash = first.computeHash();
    try (try first.mutable()).add(2);
    try testing.expectEqual(box, first.box);
    try testing.expect(hash != first.computeHash());
    try testing.expectEqual(first.get().computeHash(), first.computeHash());
}

test "an empty value is equal to one that was never changed" {
    const testing = std.testing;
    var untouched: Shared(Numbers) = .init(testing.allocator);
    defer untouched.deinit();
    var touched: Shared(Numbers) = .init(testing.allocator);
    defer touched.deinit();
    _ = try touched.mutable();
    try testing.expect(untouched.eql(&touched));
    try testing.expectEqual(untouched.computeHash(), touched.computeHash());
}

fn changeSharedValue(allocator: std.mem.Allocator) !void {
    var first: Shared(Numbers) = .init(allocator);
    defer first.deinit();
    try (try first.mutable()).add(1);
    var second = first.share();
    defer second.deinit();
    try (try second.mutable()).add(2);
    try std.testing.expectEqual(1, first.get().items.items.len);
}

test "a failed allocation leaves the owners intact" {
    try std.testing.checkAllAllocationFailures(std.testing.allocator, changeSharedValue, .{});
}
