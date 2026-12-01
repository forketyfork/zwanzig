// EXPECT: line=2 rule=unused-parameter message=Unused parameter 'value'
pub fn make(value: i32) type {
    return struct {
        pub fn get(value: i32) i32 {
            return value;
        }
    };
}
