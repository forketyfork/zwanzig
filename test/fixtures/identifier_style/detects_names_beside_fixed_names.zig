// The author chooses these names, although they are next to names that are fixed.
// EXPECT: line=15 rule=identifier-style message=constant 'alias_Of' should use snake_case
// EXPECT: line=17 rule=identifier-style message=parameter 'Env' should use snake_case
// EXPECT: line=18 rule=identifier-style message=variable 'LocalValue' should use snake_case
// EXPECT: line=23 rule=identifier-style message=function 'Inline_Helper' should use camelCase
// EXPECT: line=26 rule=identifier-style message=function 'DllMain' should use camelCase
// EXPECT: line=29 rule=identifier-style message=function 'DllMainHelper' should use camelCase
// EXPECT: line=31 rule=identifier-style message=function 'Exported_Later' should use camelCase
// EXPECT: line=38 rule=identifier-style message=function 'WinMain' should use camelCase
// EXPECT: line=41 rule=identifier-style message=constant 'PATH_MAX' should use snake_case
// EXPECT: line=45 rule=identifier-style message=constant 'NAME_MAX' should use snake_case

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

// `std` cannot see a private declaration.
fn WinMain() void {}

pub const Limits = struct {
    pub const PATH_MAX = 4096;
};

pub const os = struct {
    const NAME_MAX = 255;
};
