// EXPECT: none
const std = @import("std");
extern fn join() [:0]const u8;
extern fn unknown() @import("other").Text;

pub fn belowTheLength(s: []const u8, i: usize) u8 {
    if (i < s.len) return s[i];
    return 0;
}

pub fn everyIndex(s: []const u8) u32 {
    var i: usize = 0;
    var sum: u32 = 0;
    while (i < s.len) : (i += 1) sum += s[i];
    return sum;
}

pub fn afterScan(s: []const u8) u8 {
    var i: usize = 0;
    while (i < s.len and s[i] == ' ') i += 1;
    if (i == s.len) return 0;
    return s[i];
}

pub fn restOfTheText(s: []const u8) u8 {
    var i: usize = 0;
    while (i < s.len and s[i] == ' ') i += 1;
    if (s.len - i < 4) return 0;
    return s[i];
}

/// The limit of `i` says nothing about `i + 1`.
pub fn pairs() u32 {
    const arr = [_]u32{ 1, 2, 3, 4 };
    var i: usize = 0;
    var sum: u32 = 0;
    while (i < 4) : (i += 2) sum += arr[i] * arr[i + 1];
    return sum;
}

pub fn sentinel(s: [:0]const u8) u8 {
    const joined = join();
    return s[s.len] + joined[joined.len];
}

pub fn perhapsSentinel() u8 {
    const text = unknown();
    return text[text.len];
}

/// Different limits on two paths are not a check that allows the length.
pub fn joinedLimits(r: []u8, a: []const u8, more: bool) void {
    if (more) {
        std.debug.assert(r.len > a.len);
    } else {
        std.debug.assert(r.len >= a.len);
    }
    if (more) r[a.len] = 1;
}

pub fn notEmpty(s: []const u8) u8 {
    if (s.len == 0) return 0;
    return s[0] + s[s.len - 1];
}

/// The low bits of a large value are a small one.
pub fn truncated(hash: u32, slots: *const [16]u8) u8 {
    if (hash == 0 or hash > 4096) return 0;
    if (hash == 100) return slots[@as(u4, @truncate(hash))];
    return slots[@as(u4, @truncate(hash))];
}

pub fn sameBits(x: i8, table: *const [256]u8) u8 {
    if (x < 0) return table[@as(u8, @bitCast(x))];
    return 0;
}
