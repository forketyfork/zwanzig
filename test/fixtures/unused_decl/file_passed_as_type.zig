// EXPECT: line=17 rule=unused-decl severity=warning message=Function 'notUsed' is never used

fn step(comptime x: anytype) void {
    x.throughAnytype();
}

fn each(comptime T: type) void {
    const U = T;
    U.throughAlias();
    inline for (.{T}) |V| V.throughCapture();
}

fn throughAnytype() void {}
fn throughAlias() void {}
fn throughCapture() void {}

fn notUsed() void {}

pub fn main() void {
    step(@This());
    each(@This());
}
