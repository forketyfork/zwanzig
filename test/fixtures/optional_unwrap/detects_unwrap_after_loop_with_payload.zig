// After a loop that asks for a payload, the optional is null.
// EXPECT: line=11 rule=optional-unwrap severity=warning
// EXPECT: line=20 rule=optional-unwrap severity=warning
const Node = struct { next: ?*Node, value: u32 };

pub fn last(head: ?*Node) u32 {
    var node = head;
    while (node) |known| {
        node = known.next;
    }
    return node.?.value;
}

pub fn inElse(first: ?u32) u32 {
    var value = first;
    while (value) |known| {
        if (known == 3) return 1;
        value = null;
    } else {
        const result = value.?;
        return result;
    }
}
