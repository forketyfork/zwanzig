// The call can change the variable. The loop condition is evaluated after it, so the value from
// before the call does not count in the body.
// EXPECT: none
extern fn fill(p: *?u8) void;

pub fn quotients(d: u8) u8 {
    var x: ?u8 = 0;
    fill(&x);
    var result: u8 = 0;
    while (x != null) {
        result = d / x.?;
        fill(&x);
    }
    return result;
}
