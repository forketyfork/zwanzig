// EXPECT: line=2 rule=unused-parameter message=Unused parameter 'blk'
pub fn make(blk: i32) type {
    return struct {
        pub fn get() i32 {
            return blk: {
                break :blk 1;
            };
        }
    };
}
