const std = @import("std");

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

const ArrayHolder = struct {
    ptr: *u8,
    data: [4]u8,
};

fn scalarFieldOfPointerHolder(items: []const Item, index: usize) bool {
    const copy = items[index];
    var scanner = Scanner{ .item = &copy, .changed = false, .count = 0 };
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

fn addressOfElementOfLocalSlice(allocator: std.mem.Allocator) !*u8 {
    const heap: []u8 = try allocator.alloc(u8, 4);
    return &heap[1];
}

fn addressOfElementOfInferredHeapSlice(allocator: std.mem.Allocator) !struct { ptr: *u8 } {
    const heap = try allocator.alloc(u8, 4);
    return .{ .ptr = &heap[1] };
}

fn addressThroughPointerAlias(items: []Item, index: usize) struct { ptr: *u32 } {
    const ItemPtr = *Item;
    const item: ItemPtr = &items[index];
    return .{ .ptr = &item.tree };
}

fn sliceElementCopied() struct { first: u8 } {
    var buf: [4]u8 = undefined;
    const slice: []u8 = buf[0..];
    return .{ .first = slice[0] };
}

fn sliceLengthCopied() struct { len: usize } {
    var buf: [4]u8 = undefined;
    const held = View{ .view = buf[0..], .len = 4 };
    return .{ .len = held.view.len };
}

fn sliceLengthRead() usize {
    var buf: [4]u8 = undefined;
    const held = View{ .view = buf[0..], .len = 4 };
    return held.view.len;
}

fn arrayFieldOfPointerHolder(n: u8) [4]u8 {
    var local: u8 = n;
    const holder = ArrayHolder{ .ptr = &local, .data = @splat(n) };
    return holder.data;
}

fn scalarFieldOfFunctionLocalStruct() usize {
    const Local = struct { ptr: *u8, count: usize };
    var byte: u8 = 0;
    const holder = Local{ .ptr = &byte, .count = 1 };
    return holder.count;
}

fn scalarFieldOfInlineStructType() usize {
    var byte: u8 = 0;
    const holder: struct { ptr: *u8, count: usize } = .{ .ptr = &byte, .count = 1 };
    return holder.count;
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
