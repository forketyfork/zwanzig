// Memory from a `FixedBufferAllocator` over a local buffer lies in the frame, whatever the
// allocator is called: it is not new memory, and it does not outlive the function. A method
// named `allocator` that returns something else than `std.mem.Allocator` gives no allocator.

const std = @import("std");

const Node = struct { base: u32, next: ?*Node };

fn result() *Node {
    var buf: [64]u8 = undefined;
    var fba = std.heap.FixedBufferAllocator.init(&buf);
    return fba.allocator().create(Node) catch unreachable;
}

fn fieldOfResult() *u32 {
    var buf: [64]u8 = undefined;
    var fba = std.heap.FixedBufferAllocator.init(&buf);
    const n = fba.allocator().create(Node) catch unreachable;
    return &n.base;
}

fn elementOfResult() *u32 {
    var buf: [64]u8 = undefined;
    var fba = std.heap.FixedBufferAllocator.init(buf[0..]);
    const nodes = fba.allocator().alloc(Node, 2) catch unreachable;
    return &nodes[1].base;
}

fn throughLocalAllocatorValue() []u8 {
    var buf: [64]u8 = undefined;
    var fba = std.heap.FixedBufferAllocator.init(&buf);
    const a = fba.allocator();
    return a.alloc(u8, 4) catch unreachable;
}

fn throughLocalNamedAllocator() ![]u8 {
    var buf: [64]u8 = undefined;
    var fba = std.heap.FixedBufferAllocator.init(&buf);
    const allocator = fba.allocator();
    const bytes = try allocator.dupe(u8, "abc");
    return bytes;
}

fn declLiteralInit() !*Node {
    var buf: [64]u8 = undefined;
    var fba: std.heap.FixedBufferAllocator = .init(&buf);
    return fba.allocator().create(Node);
}

fn formatted(n: u32) ![]u8 {
    var buf: [64]u8 = undefined;
    var fba = std.heap.FixedBufferAllocator.init(&buf);
    return std.fmt.allocPrint(fba.allocator(), "{d}", .{n});
}

const Factory = struct {
    fn create(self: Factory, comptime T: type) T {
        _ = self;
        return undefined;
    }
};

const Registry = struct {
    fn allocator(self: *Registry) Factory {
        _ = self;
        return .{};
    }
};

fn methodNamedAllocator(registry: *Registry) *u32 {
    const n = registry.allocator().create(Node);
    return &n.base;
}

// EXPECT: line=12 rule=stack-escape-engine severity=error message=Stack-backed value escapes via return value
// EXPECT: line=19 rule=stack-escape-engine severity=error message=Stack-backed value escapes via return value
// EXPECT: line=26 rule=stack-escape-engine severity=error message=Stack-backed value escapes via return value
// EXPECT: line=33 rule=stack-escape-engine severity=error message=Stack-backed value escapes via return value
// EXPECT: line=41 rule=stack-escape-engine severity=error message=Stack-backed value escapes via return value
// EXPECT: line=47 rule=stack-escape-engine severity=error message=Stack-backed value escapes via return value
// EXPECT: line=53 rule=stack-escape-engine severity=error message=Stack-backed value escapes via return value
// EXPECT: line=72 rule=stack-escape-engine severity=error message=Stack-backed value escapes via return value
