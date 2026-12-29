// An assignment to a variable voids a null check on its fields.
// EXPECT: line=22 rule=optional-unwrap message=forced optional unwrap
// EXPECT: line=29 rule=optional-unwrap message=forced optional unwrap
// EXPECT: line=38 rule=optional-unwrap message=forced optional unwrap
// EXPECT: line=45 rule=optional-unwrap message=forced optional unwrap
// EXPECT: line=52 rule=optional-unwrap message=forced optional unwrap
// EXPECT: line=58 rule=optional-unwrap message=forced optional unwrap
// EXPECT: line=64 rule=optional-unwrap message=forced optional unwrap
// EXPECT: line=71 rule=optional-unwrap message=forced optional unwrap
// EXPECT: line=79 rule=optional-unwrap message=forced optional unwrap
// EXPECT: line=86 rule=optional-unwrap message=forced optional unwrap
const std = @import("std");

const Inner = struct { value: ?u8 };
const Box = struct { value: ?u8, inner: Inner };
const Node = struct { next: ?*Node, value: ?u8 };

fn afterEarlyReturn(first: Box, second: Box) u8 {
    var box = first;
    if (box.value == null) return 0;
    box = second;
    return box.value.?;
}

fn insideIf(first: Box, second: Box) u8 {
    var box = first;
    if (box.value != null) {
        box = second;
        return box.value.?;
    }
    return 0;
}

fn nestedField(first: Box, second: Box) u8 {
    var box = first;
    if (box.inner.value == null) return 0;
    box = second;
    return box.inner.value.?;
}

fn assignedMiddleOfChain(first: Box, second: Box) u8 {
    var box = first;
    if (box.inner.value == null) return 0;
    box.inner = second.inner;
    return box.inner.value.?;
}

fn afterTestAssertion(first: Box, second: Box) !u8 {
    var box = first;
    try std.testing.expect(box.value != null);
    box = second;
    return box.value.?;
}

fn assignedThroughPointer(box: *Box, second: Box) u8 {
    if (box.value == null) return 0;
    box.* = second;
    return box.value.?;
}

fn assignedElement(boxes: []Box, second: Box) u8 {
    if (boxes[0].value == null) return 0;
    boxes[0] = second;
    return boxes[0].value.?;
}

fn inShortCircuit(first: Box, second: Box) bool {
    var box = first;
    return box.value != null and blk: {
        box = second;
        break :blk box.value.? > 0;
    };
}

fn afterNonNullFieldAssignment(first: Box, second: Box) u8 {
    var box = first;
    box.value = 5;
    box = second;
    return box.value.?;
}

fn movedToNextNode(first: *Node) u8 {
    var node = first;
    while (node.value != null) {
        node = node.next orelse return 0;
        return node.value.?;
    }
    return 0;
}
