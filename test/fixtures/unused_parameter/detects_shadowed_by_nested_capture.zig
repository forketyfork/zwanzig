// Test: a capture of the same name in a nested function hides the parameter
// EXPECT: line=3 rule=unused-parameter message=Unused parameter 'item'
pub fn make(item: u8) type {
    return struct {
        pub fn sum(items: []const u8) usize {
            var total: usize = 0;
            for (items) |item| total += item;
            return total;
        }
    };
}
