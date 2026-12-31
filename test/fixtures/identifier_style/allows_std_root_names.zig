// `std` looks up these root declarations by name.
// EXPECT: none

pub const std_options_FilePermissions = u32;

pub const os = struct {
    pub const PATH_MAX = 4096;
    pub const NAME_MAX = 255;
};

pub fn std_options_cwd() void {}

pub fn std_options_elf_debug_info_search_paths() void {}

pub fn DllMain() void {}

pub fn EfiMain() void {}

pub fn WinMain() void {}

pub fn WinMainCRTStartup() void {}
