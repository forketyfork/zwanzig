// EXPECT: none
pub fn Table(comptime n: usize) type {
    const values = [_]usize{ n, n + 1 };
    return struct {
        pub fn first() *const usize {
            return &values[0];
        }

        pub fn all() []const usize {
            return values[0..];
        }
    };
}
