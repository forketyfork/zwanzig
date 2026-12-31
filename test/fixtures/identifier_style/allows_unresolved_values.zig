// EXPECT: none
// The case of a referenced name does not tell that a value is a type (#319).
const std = @import("std");
const dep = @import("dep");
const record = @import("record");

const decoder = std.base64.standard.Decoder;
const event = record.Event.MouseEvent;
const noop_callback = dep.NoopCallback(@This());
const noopCallback = dep.NoopCallback(@This());
const Callback = dep.Callback(@This());

const default_value = dep.Default;
const made = dep.Make();

// Callables are camelCase.
pub fn sort(comptime lessThan: fn (u8, u8) bool, compare: *const fn (u8) bool, comptime key_of: anytype) void {
    _ = lessThan;
    _ = compare;
    _ = key_of(1);
}

pub fn run(handler: ?*const fn () void, visit: anytype) void {
    if (handler) |onDone| onDone();
    visit(1);
    var onExit: *const fn () void = undefined;
    _ = &onExit;
}

pub fn call(comptime hashOf: anytype) usize {
    return hashOf(1);
}
