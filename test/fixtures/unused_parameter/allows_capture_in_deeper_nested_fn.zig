// EXPECT: none
pub fn make(comptime T: type) type {
    return struct {
        pub fn middle() type {
            return struct {
                pub fn get(x: T) T {
                    return x;
                }
            };
        }
    };
}
