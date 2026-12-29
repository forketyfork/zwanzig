// EXPECT: none
pub fn Wrap(comptime T: type, comptime f: fn (*T) void) type {
    return struct {
        pub fn call(x: *T) void {
            f(x);
        }
    };
}

pub fn callbackOf(comptime T: type, comptime f: fn (*T) void) *const fn (*T) void {
    const Adapter = struct {
        fn call(x: *T) void {
            f(x);
        }
    };
    return &Adapter.call;
}
