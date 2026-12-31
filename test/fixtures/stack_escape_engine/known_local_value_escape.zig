// `&x.field` points into the frame when `x` is known to hold the struct, and `&x` always does.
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
    const node: package.Node = package.first();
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

fn dereferenced(source: anytype) *const u32 {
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

// EXPECT: line=13 rule=stack-escape-engine severity=error
// EXPECT: line=18 rule=stack-escape-engine severity=error
// EXPECT: line=23 rule=stack-escape-engine severity=error
// EXPECT: line=28 rule=stack-escape-engine severity=error
// EXPECT: line=33 rule=stack-escape-engine severity=error
// EXPECT: line=39 rule=stack-escape-engine severity=error
// EXPECT: line=44 rule=stack-escape-engine severity=error
// EXPECT: line=49 rule=stack-escape-engine severity=error
// EXPECT: line=54 rule=stack-escape-engine severity=error
// EXPECT: line=63 rule=stack-escape-engine severity=error
// EXPECT: line=68 rule=stack-escape-engine severity=error
// EXPECT: line=77 rule=stack-escape-engine severity=error
