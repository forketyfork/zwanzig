// EXPECT: line=2 rule=unused-parameter message=Unused parameter 'value'
pub fn make(value: i32) type {
    return struct {
        pub fn middle(comptime value: i32) type {
            return struct {
                pub fn get() i32 {
                    return value;
                }
            };
        }
    };
}
