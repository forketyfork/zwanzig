// EXPECT: none
// Each of these may be what the name says, so nothing is reported.
const std = @import("std");
const dep = @import("dep");
const c = @import("c");
const is_mac = @import("builtin").os.tag == .macos;

fn childOf(comptime T: type) ?type {
    return switch (@typeInfo(T)) {
        .pointer => |p| p.child,
        else => null,
    };
}

pub fn elemSize(comptime T: type) usize {
    const maybe_child = childOf(T);
    if (maybe_child) |Child| return @sizeOf(Child);
    return @sizeOf(T);
}

// The elements of a tuple need not have one kind.
const entry = .{ "name", dep.Type };
const Entry = entry[1];
const with_default = .{ u8, dep.Default };
const default_value = with_default[1];

pub fn mixed() void {
    inline for (.{ u8, dep.Default }) |v| _ = v;
}

// The branches of a condition that is known at compile time need not have one kind.
const Tracer = if (dep.enabled) dep.Tracer else {};
const sdl = if (dep.enabled) dep.SDL else void;
const TIOCSCTTY = if (is_mac) 536900705 else c.TIOCSCTTY;
const O_CLOEXEC = switch (dep.tag) {
    .linux => c.O_CLOEXEC,
    else => 0,
};

// A type that is not found may be a function type.
const allocFn: *const std.mem.Allocator.AllocFn = undefined;
const onDone: dep.Callback = undefined;
const Holder = struct { cb: dep.Callback };

pub fn run(holder: Holder) void {
    const onEvent = holder.cb;
    _ = onEvent;
}

pub fn size(comptime ptr: anytype) usize {
    const T = ptr.*;
    return @sizeOf(T);
}

// The label of a nested function is another label.
const Impl = blk: {
    const S = struct {
        fn one() u8 {
            return blk: {
                break :blk 1;
            };
        }
    };
    break :blk dep.Wrap(S);
};

// A lowercase name with the C suffix may be a value.
const dt = dep.state.delta_t;
const Pid = std.c.pid_t;

// A tuple that a call or another name gives may hold types.
pub fn destructure(comptime pairs: anytype) usize {
    const ZigType, const zig_name = pairs[0];
    _ = zig_name;
    return @sizeOf(ZigType);
}

// The port of a C macro computes a C constant.
const TIOC_EXCL = dep.IOCTL.IO('t', 13);
