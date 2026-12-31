// `std` looks up these root declarations by name.
// EXPECT: none

pub const std_options_FilePermissions = u32;

pub fn DllMain() void {}

pub fn EfiMain() void {}

pub fn WinMain() void {}

pub fn WinMainCRTStartup() void {}
