// The author chooses these names, although they are next to names that are fixed.
// EXPECT: line=12 rule=identifier-style message=constant 'alias_Of' should use snake_case
// EXPECT: line=14 rule=identifier-style message=parameter 'Env' should use snake_case
// EXPECT: line=15 rule=identifier-style message=variable 'LocalValue' should use snake_case
// EXPECT: line=20 rule=identifier-style message=function 'Inline_Helper' should use camelCase
// EXPECT: line=23 rule=identifier-style message=function 'DllMain' should use camelCase
// EXPECT: line=26 rule=identifier-style message=function 'DllMainHelper' should use camelCase
// EXPECT: line=28 rule=identifier-style message=function 'Exported_Later' should use camelCase

pub extern var kSomeCounter: c_int;

pub const alias_Of = kSomeCounter;

export fn onEvent(Env: c_int) void {
    var LocalValue = Env;
    _ = &LocalValue;
}

// `inline` is not a linker modifier.
inline fn Inline_Helper() void {}

const Nested = struct {
    pub fn DllMain() void {}
};

pub fn DllMainHelper() void {}

fn Exported_Later() callconv(.c) void {}

comptime {
    @export(&Exported_Later, .{ .name = "Exported_Later" });
}
