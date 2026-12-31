// EXPECT: none
// A value whose type holds no pointer points nowhere, whatever it was read from.
const std = @import("std");

const Mode = enum { fast, slow };
const Kind = union(enum) { count: u32, none };
const Stats = struct {
    n: ?u32,
    last: error{Bad}!u8,
    mode: Mode,
    kind: Kind,
    lanes: @Vector(4, u8),

    const Self = @This();

    fn same(self: anytype) Self {
        return self.stats;
    }
};
const State = struct { stats: Stats, mode: Mode, count: usize };

fn Pair(comptime T: type) type {
    return struct {
        first: u32,
        second: Mode,
        const Item = T;
    };
}

fn sum(bytes: []const u8) usize {
    return bytes.len;
}

fn first(bytes: []const u8) u8 {
    return bytes[0];
}

fn statsOf(state: anytype) Stats {
    return state.stats;
}

fn modeOf(state: anytype) Mode {
    return state.mode;
}

fn pairOf(state: anytype) Pair(u8) {
    return state.pair;
}

fn unresolved(state: anytype) @TypeOf(state.count) {
    return state.count;
}

fn whole(state: anytype) @TypeOf(state) {
    return state;
}

fn length() usize {
    var buf: [8]u8 = undefined;
    return sum(&buf);
}

fn deducedLength() @TypeOf(sum("")) {
    var buf: [8]u8 = undefined;
    return sum(&buf);
}

fn deducedByte() @TypeOf(first("")) {
    var buf: [8]u8 = undefined;
    return first(&buf);
}

fn stats() @TypeOf(statsOf(undefined)) {
    var state: State = undefined;
    return statsOf(&state);
}

fn statsThroughSelf() @TypeOf(Stats.same(undefined)) {
    var state: State = undefined;
    return Stats.same(&state);
}

fn mode() @TypeOf(modeOf(undefined)) {
    var state: State = undefined;
    return modeOf(&state);
}

fn pair() @TypeOf(pairOf(undefined)) {
    var state: State = undefined;
    return pairOf(&state);
}

fn fieldThroughAnytype() @TypeOf(@as(usize, 0)) {
    var state: State = undefined;
    return unresolved(&state);
}

fn declaredResult() error{Bad}!?Stats {
    var state: State = undefined;
    return whole(&state).stats;
}

fn declaredVoid() anyerror!void {
    var state: State = undefined;
    return whole(&state).stats;
}

fn declaredLocal() Named {
    var state: State = undefined;
    const n: usize = whole(&state);
    return .{ .n = n, .bytes = "" };
}

fn assignedLocal() Named {
    var state: State = undefined;
    var n: usize = 0;
    n = whole(&state);
    return .{ .n = n, .bytes = "" };
}

const Named = struct { n: usize, bytes: []const u8 };

fn literalField() Named {
    var state: State = undefined;
    return Named{ .n = whole(&state), .bytes = "" };
}

fn literalFieldInLocal() Named {
    var state: State = undefined;
    const named = Named{ .n = whole(&state), .bytes = "" };
    return named;
}

fn lengthOf(p: anytype) @TypeOf(p) {
    return p;
}

fn literalWithoutType() Named {
    var buf: [8]u8 = undefined;
    return .{ .n = lengthOf(&buf).len, .bytes = "" };
}

fn literalInTypedLocal() Named {
    var buf: [8]u8 = undefined;
    const named: Named = .{ .n = lengthOf(&buf).len, .bytes = "" };
    return named;
}

fn literalAssigned() error{Bad}!?Named {
    var buf: [8]u8 = undefined;
    var named: Named = undefined;
    named = .{ .n = lengthOf(&buf).len, .bytes = "" };
    return named;
}

const User = struct { name: []const u8 };

fn nameOf(user: anytype) []const u8 {
    return user.name;
}

fn groupedPointerArgument() []const u8 {
    var user: User = .{ .name = "x" };
    return nameOf((&user));
}

fn chosenPointerArgument(first_one: bool) []const u8 {
    var a: User = .{ .name = "a" };
    var b: User = .{ .name = "b" };
    return nameOf(if (first_one) &a else &b);
}

fn copiedPointerArgument() []const u8 {
    var user: User = .{ .name = "x" };
    const p = &user;
    const q = p;
    return nameOf(q);
}

fn pointerFieldArgument() []const u8 {
    var user: User = .{ .name = "x" };
    const holder = .{ .inner = &user };
    return nameOf(holder.inner);
}

fn literalInBranch(empty: bool) Named {
    var buf: [8]u8 = undefined;
    return if (empty) .{ .n = 0, .bytes = "" } else .{ .n = lengthOf(&buf).len, .bytes = "" };
}

fn literalInArray() [2]Named {
    var buf: [8]u8 = undefined;
    return .{ .{ .n = lengthOf(&buf).len, .bytes = "" }, .{ .n = 0, .bytes = "" } };
}
