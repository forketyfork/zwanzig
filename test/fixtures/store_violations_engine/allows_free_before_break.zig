const std = @import("std");
// zwanzig-disable: unused-decl

// The code behind the `break`, the next iteration and the `else` of the loop do not run after
// the release.

fn add(_: []u8, _: u8) error{Full}!void {}

fn build(allocator: std.mem.Allocator, keys: []const u8) !?[]u8 {
    const buckets = try allocator.alloc(u8, 16);
    for (keys) |key| {
        add(buckets, key) catch |err| switch (err) {
            error.Full => {
                allocator.free(buckets);
                break;
            },
        };
    } else {
        return buckets;
    }
    return null;
}

fn firstValid(allocator: std.mem.Allocator, keys: []const u8) !void {
    for (keys) |key| {
        const copy = try allocator.alloc(u8, key);
        if (key == 0) {
            allocator.free(copy);
            continue;
        }
        copy[0] = key;
        allocator.free(copy);
    }
}

// Widening at the joins hides the violation that a missing jump gives.
// CONFIG: {"use_widening": false}
// EXPECT: none
