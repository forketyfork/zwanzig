// A method named like an allocator call on something that is not an allocator does not make
// heap memory: the by-value result is still stored in the frame.

const Base = struct { tag: u8 };
const Node = struct { base: Base, value: u32 };

const Factory = struct {
    fn create(self: Factory) Node {
        _ = self;
        return .{ .base = .{ .tag = 0 }, .value = 0 };
    }
};

fn notAnAllocator(factory: Factory) *Base {
    const node = factory.create();
    return &node.base;
}

const Allocator = struct {
    fn create(self: Allocator) Node {
        _ = self;
        return .{ .base = .{ .tag = 0 }, .value = 0 };
    }
};

fn localTypeNamedAllocator(pool: Allocator) *Base {
    const node = pool.create();
    return &node.base;
}

// EXPECT: line=16 rule=stack-escape-engine severity=error message=Stack-backed value escapes via return value
// EXPECT: line=28 rule=stack-escape-engine severity=error message=Stack-backed value escapes via return value
