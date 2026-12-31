// A guard from before a call does not outlive a later check that finds the optional null.
// EXPECT: line=12 rule=optional-unwrap message=forced optional unwrap
extern fn log() void;
var shared: ?u8 = null;

pub fn checkedAgain() u8 {
    if (shared == null) return 0;
    log();
    if (shared) |value| {
        return value;
    } else {
        return shared.?;
    }
}
