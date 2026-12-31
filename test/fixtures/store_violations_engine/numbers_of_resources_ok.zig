const std = @import("std");
const posix = std.posix;
const Allocator = std.mem.Allocator;
// zwanzig-disable: unused-decl

// A number made from a pointer or a descriptor is no name of the resource.

fn slotOfDescriptor(self: anytype) !void {
    const fd = try posix.open("a", .{}, 0);
    const slot: usize = @intCast(fd);
    posix.close(fd);
    self.forget(slot);
}

fn addressAsKey(allocator: Allocator, p: *u64, live: anytype) void {
    const address = @intFromPtr(p);
    allocator.destroy(p);
    live.remove(address);
}

fn returnedAddress(allocator: Allocator, p: *u64) usize {
    const address = @intFromPtr(p);
    allocator.destroy(p);
    return address;
}

fn closedThroughCast() !void {
    const fd = try posix.open("a", .{}, 0);
    const number: i64 = fd;
    posix.close(@intCast(number));
}

fn closedThroughNumber() !void {
    const fd = try posix.open("a", .{}, 0);
    const number: i32 = @intCast(fd);
    posix.close(number);
}

fn closedNumberOfCaller(table: anytype, number: usize) void {
    posix.close(@intCast(number));
    table.remove(number);
}

fn addressesInTurn(allocator: Allocator, base: usize) void {
    var address = base;
    allocator.destroy(@as(*u64, @ptrFromInt(address)));
    address += 8;
    allocator.destroy(@as(*u64, @ptrFromInt(address)));
}

// CONFIG: {"use_widening": false}
// EXPECT: none
