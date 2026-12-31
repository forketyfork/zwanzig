// `&x.field` points into the frame when `x` is known to hold the struct, and `&x` always does.
const std = @import("std");
const package = @import("package");

const Position = struct { line: u32 };
const Node = struct { count: u32, position: Position };

fn make(count: u32) !Node {
    return .{ .count = count, .position = .{ .line = 0 } };
}

fn address() *const package.Node {
    const node = package.first();
    return &node;
}

fn annotated() *const u32 {
    const node: Node = package.first();
    return &node.count;
}

fn resolvedCall() !*const u32 {
    const node = try make(1);
    return &node.count;
}

fn literal(count: u32) *const u32 {
    const node = Node{ .count = count, .position = .{ .line = 0 } };
    return &node.count;
}

fn anonymousLiteral(count: u32) *const u32 {
    const node = .{ .count = count };
    return &node.count;
}

fn copyOfLiteral(count: u32) *const u32 {
    const node = .{ .count = count };
    const same = node;
    return &same.count;
}

fn dereferenced(source: *const Node) *const u32 {
    const node = source.*;
    return &node.count;
}

fn handlerValue(count: u32) *const u32 {
    const node = package.make() catch Node{ .count = count, .position = .{ .line = 0 } };
    return &node.count;
}

fn chosenValue(first: bool, count: u32) *const u32 {
    const node = if (first) package.first() else Node{ .count = count, .position = .{ .line = 0 } };
    return &node.count;
}

fn switchedValue(count: u32) *const u32 {
    const node = switch (count) {
        0 => return &package.zero,
        1 => package.first(),
        else => Node{ .count = count, .position = .{ .line = 0 } },
    };
    return &node.count;
}

fn nestedField(count: u32) !*const u32 {
    const node = try make(count);
    return &node.position.line;
}

fn create(comptime T: type) !T {
    return error.Failed;
}

fn typeArgument() !*const u32 {
    const node = try create(Node);
    return &node.count;
}

fn labeledBlock(count: u32) *const u32 {
    const node = blk: {
        if (count == 0) break :blk package.first();
        break :blk Node{ .count = count, .position = .{ .line = 0 } };
    };
    return &node.count;
}

fn zeroed() *const u32 {
    var node = std.mem.zeroes(Node);
    node.count = 1;
    return &node.count;
}

const makeAlias = make;

fn functionAlias() !*const u32 {
    const node = try makeAlias(1);
    return &node.count;
}

fn standardType() *const u64 {
    const timer: std.time.Timer = package.timer();
    return &timer.started;
}

const Block = struct { bytes: [8]u8, rows: [2][4]u8 };

fn sliceThroughPointer() []u8 {
    var block: Block = undefined;
    const p = &block;
    return p.bytes[0..];
}

fn sliceThroughTypedPointer() []u8 {
    var block: Block = undefined;
    const p: *Block = &block;
    return p.bytes[0..2];
}

fn sliceOfRowThroughPointer() []u8 {
    var block: Block = undefined;
    const p = &block;
    return p.rows[0][0..];
}

// EXPECT: line=14 rule=stack-escape-engine severity=error
// EXPECT: line=19 rule=stack-escape-engine severity=error
// EXPECT: line=24 rule=stack-escape-engine severity=error
// EXPECT: line=29 rule=stack-escape-engine severity=error
// EXPECT: line=34 rule=stack-escape-engine severity=error
// EXPECT: line=40 rule=stack-escape-engine severity=error
// EXPECT: line=45 rule=stack-escape-engine severity=error
// EXPECT: line=50 rule=stack-escape-engine severity=error
// EXPECT: line=55 rule=stack-escape-engine severity=error
// EXPECT: line=64 rule=stack-escape-engine severity=error
// EXPECT: line=69 rule=stack-escape-engine severity=error
// EXPECT: line=78 rule=stack-escape-engine severity=error
// EXPECT: line=86 rule=stack-escape-engine severity=error
// EXPECT: line=92 rule=stack-escape-engine severity=error
// EXPECT: line=99 rule=stack-escape-engine severity=error
// EXPECT: line=104 rule=stack-escape-engine severity=error
// EXPECT: line=112 rule=stack-escape-engine severity=error
// EXPECT: line=118 rule=stack-escape-engine severity=error
// EXPECT: line=124 rule=stack-escape-engine severity=error
