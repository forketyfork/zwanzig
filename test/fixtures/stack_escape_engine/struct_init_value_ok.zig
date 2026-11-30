const Item = struct {
    tree: u32,
    name: []const u8,
};

const Scanner = struct {
    item: *const Item,
    changed: bool,
    count: usize,
};

const Packed = struct {
    data: [4]u8,
    len: usize,
};

const View = struct {
    view: []u8,
    len: usize,
};

fn scalarFieldOfPointerHolder(items: []const Item, index: usize) bool {
    const item = &items[index];
    var scanner = Scanner{ .item = &item.name, .changed = false, .count = 0 };
    scanner.count += 1;
    return scanner.changed;
}

fn addressOfSliceParameterElement(items: []const Item, index: usize) *const Item {
    const item = &items[index];
    const holder = Scanner{ .item = item, .changed = false, .count = 0 };
    return holder.item;
}

fn addressOfFieldThroughLocalPointer(items: []Item, index: usize) *u32 {
    const item = &items[index];
    return &item.tree;
}

fn addressOfElementOfLocalSlice(allocator: @import("std").mem.Allocator) !*u8 {
    const heap: []u8 = try allocator.alloc(u8, 4);
    return &heap[1];
}

fn scalarFieldOfStackHolder() usize {
    var buf: [4]u8 = undefined;
    const held = View{ .view = buf[0..], .len = 4 };
    return held.len;
}

fn arrayCopiedIntoStruct(n: u8) Packed {
    var buf: [4]u8 = @splat(n);
    return .{ .data = buf, .len = 4 };
}

fn elementCopiedIntoStruct(n: u8) struct { first: u8 } {
    var buf: [4]u8 = @splat(n);
    return .{ .first = buf[0] };
}

// EXPECT: none
