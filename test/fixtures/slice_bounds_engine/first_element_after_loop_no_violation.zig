// Every loop has a path where it ends at once. That `i < s.len` is false for `i = 0` there is no
// reason to think that the slice is empty.
// EXPECT: none
// CONFIG: {"use_widening": false}
extern fn work(x: u8) bool;

pub fn first(s: []const u8) u8 {
    var i: usize = 0;
    while (i < s.len) : (i += 1) {
        _ = work(s[i]);
        break;
    }
    return s[0];
}
