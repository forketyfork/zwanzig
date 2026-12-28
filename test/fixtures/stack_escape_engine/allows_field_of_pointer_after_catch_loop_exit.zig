// `get() catch continue` yields only the pointer that `get` returns, so a field reached
// through it is not in this stack frame.
// EXPECT: none
const Node = struct { base: u32 };

var shared: Node = .{ .base = 1 };

fn get() !*Node {
    return &shared;
}

fn viaContinue() *u32 {
    while (true) {
        const node = get() catch continue;
        return &node.base;
    }
}

fn viaBreak() ?*u32 {
    while (true) {
        const node = get() catch break;
        return &node.base;
    }
    return null;
}
