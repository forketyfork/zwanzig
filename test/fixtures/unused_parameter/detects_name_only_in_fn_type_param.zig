// EXPECT: line=2 rule=unused-parameter message=Unused parameter 'value'
pub fn make(value: i32) type {
    return struct {
        pub fn call(cb: *const fn (value: i32) void) void {
            cb(0);
        }
    };
}
