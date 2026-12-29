// Test: an unused declaration with a type and an alignment is reported
// EXPECT: line=3 col=7 rule=unused-decl message=never used
const buffer: [16]u8 align(16) = undefined;

const Holder = struct {
    // EXPECT: line=7 col=11 rule=unused-decl message=never used
    const scratch: [8]u8 align(8) = undefined;
    value: u8,
};

pub fn make() Holder {
    return .{ .value = 0 };
}
