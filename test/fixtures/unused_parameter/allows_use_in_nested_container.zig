// Test: a parameter used in a field type or in a parameter type of a returned container is used
// EXPECT: none
pub fn Stack(comptime T: type, comptime capacity: usize) type {
    return struct {
        items: [capacity]T = undefined,
        len: usize = 0,
    };
}

pub fn Visitor(comptime Node: type) type {
    return struct {
        pub fn visit(node: Node) void {
            _ = node;
        }
    };
}

pub fn Default(comptime T: type, comptime value: T) type {
    return struct {
        pub const default: T = value;
    };
}
