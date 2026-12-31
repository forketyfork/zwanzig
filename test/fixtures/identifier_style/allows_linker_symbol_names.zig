// The linker knows these declarations by their names.
// EXPECT: none

pub extern const kCFAllocatorDefault: ?*anyopaque;
pub extern var kSomeCounter: c_int;
pub extern "c" var NSWindowDidMove: ?*anyopaque;
extern threadlocal var TlsSlot: c_int;
export const SDL_Version: c_int = 1;
export var g_Counter: c_int = 0;
pub export const IID_IUnknown: u128 = 0;

pub extern "c" fn CFRelease(cf: ?*anyopaque) void;

export fn Java_com_example_run(env: ?*anyopaque) void {
    _ = env;
}

pub fn errorNumber() c_int {
    const c = struct {
        extern var ErrNo: c_int;
    };
    return c.ErrNo;
}
