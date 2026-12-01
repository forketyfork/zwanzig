// EXPECT: line=2 rule=unused-parameter message=Unused parameter 'unused'
pub fn make(comptime T: type, unused: i32) type {
    return struct {
        pub fn get(x: T) T {
            return x;
        }
    };
}
