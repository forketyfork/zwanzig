const std = @import("std");

/// How many calls deep the order of the worklist looks.
const depth = @import("../base.zig").default_max_inline_depth + 1;

/// Where a node is in the run of the analyzed function. The first number is the place in that
/// function, the next one the place in the function that is called there, and so on. So an inlined
/// function comes before the code behind its call. Deeper calls share the place of their caller, and
/// then the order only costs more steps.
pub const Place = struct {
    numbers: [depth]u32 = @splat(0),
    len: u32 = 0,

    pub fn append(self: *Place, number: u32) void {
        if (self.len == depth) return;
        // 0 is the call itself, which comes before the function that it calls.
        self.numbers[self.len] = number + 1;
        self.len += 1;
    }

    fn order(self: Place, other: Place) std.math.Order {
        return std.mem.order(u32, &self.numbers, &other.numbers);
    }
};

/// The nodes of the exploded graph that the engine has to process, the first place first. A node is
/// in it at most once: when its state changes before its turn, one turn is enough.
pub const Worklist = struct {
    /// A binary heap.
    items: std.ArrayList(Item) = .empty,
    /// By the index of the node.
    is_queued: std.ArrayList(bool) = .empty,

    const Item = struct {
        place: Place,
        node_index: u32,

        fn isBefore(self: Item, other: Item) bool {
            return switch (self.place.order(other.place)) {
                .lt => true,
                .gt => false,
                .eq => self.node_index < other.node_index,
            };
        }
    };

    pub fn deinit(self: *Worklist, allocator: std.mem.Allocator) void {
        self.items.deinit(allocator);
        self.is_queued.deinit(allocator);
    }

    pub fn count(self: *const Worklist) usize {
        return self.items.items.len;
    }

    pub fn push(self: *Worklist, allocator: std.mem.Allocator, node_index: u32, place: Place) std.mem.Allocator.Error!void {
        if (node_index >= self.is_queued.items.len) {
            try self.is_queued.appendNTimes(allocator, false, node_index + 1 - self.is_queued.items.len);
        }
        if (self.is_queued.items[node_index]) return;
        try self.items.append(allocator, .{ .place = place, .node_index = node_index });
        self.is_queued.items[node_index] = true;

        const items = self.items.items;
        var index = items.len - 1;
        while (index > 0) {
            const parent = (index - 1) / 2;
            if (!items[index].isBefore(items[parent])) break;
            std.mem.swap(Item, &items[index], &items[parent]);
            index = parent;
        }
    }

    pub fn pop(self: *Worklist) ?u32 {
        if (self.items.items.len == 0) return null;
        const first = self.items.swapRemove(0);
        self.is_queued.items[first.node_index] = false;

        const items = self.items.items;
        var index: usize = 0;
        while (true) {
            var next = index;
            for ([_]usize{ 2 * index + 1, 2 * index + 2 }) |child| {
                if (child < items.len and items[child].isBefore(items[next])) next = child;
            }
            if (next == index) break;
            std.mem.swap(Item, &items[index], &items[next]);
            index = next;
        }
        return first.node_index;
    }
};

fn placeAt(numbers: []const u32) Place {
    var place: Place = .{};
    for (numbers) |number| place.append(number);
    return place;
}

test "the nodes come in the order of their places" {
    const allocator = std.testing.allocator;
    var worklist: Worklist = .{};
    defer worklist.deinit(allocator);

    const places = [_][]const u32{ &.{5}, &.{ 2, 0 }, &.{2}, &.{ 2, 7, 1 }, &.{ 2, 7 }, &.{0}, &.{3}, &.{5} };
    for (places, 0..) |numbers, index| try worklist.push(allocator, @intCast(index), placeAt(numbers));
    for ([_]u32{ 5, 2, 1, 4, 3, 6, 0, 7 }) |expected| try std.testing.expectEqual(expected, worklist.pop().?);
    try std.testing.expectEqual(null, worklist.pop());
}

test "a node is queued once until its turn" {
    const allocator = std.testing.allocator;
    var worklist: Worklist = .{};
    defer worklist.deinit(allocator);

    try worklist.push(allocator, 3, placeAt(&.{1}));
    try worklist.push(allocator, 3, placeAt(&.{1}));
    try std.testing.expectEqual(@as(usize, 1), worklist.count());
    try std.testing.expectEqual(@as(u32, 3), worklist.pop().?);
    try worklist.push(allocator, 3, placeAt(&.{1}));
    try std.testing.expectEqual(@as(u32, 3), worklist.pop().?);
}

test "the calls below the greatest depth share a place" {
    var deep: Place = .{};
    for (0..depth + 2) |number| deep.append(@intCast(number));
    try std.testing.expectEqual(depth, deep.len);
}
