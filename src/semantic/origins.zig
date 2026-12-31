//! Origins: where the memory lives that the pointers in a value point to, kept per variable and
//! struct field while a dataflow follows the assignments of a function.

const std = @import("std");
const ids = @import("../ids.zig");

/// Ordered from "nothing is known" up to "a part of the value may point into the frame". A join
/// only moves up, which is what ends the dataflow.
pub const OriginKind = enum {
    unknown,
    static,
    heap,
    /// Static or heap memory, depending on the path.
    outliving,
    stack,
};

pub const Origin = struct {
    kind: OriginKind,
    token: ?u32,
    /// The local arena, list or other owner that the memory belongs to. Its `deinit` ends the life
    /// of the memory, wherever the memory lies.
    owner: ?ids.VarId = null,

    pub fn unknown() Origin {
        return .{ .kind = .unknown, .token = null };
    }
};

/// Struct field chains longer than this are folded into their prefix of this length, which
/// keeps the set of tracked paths finite.
pub const max_path_depth = 4;

/// Field id of a name that no tracked path contains; a read through it sees only its prefix.
pub const untracked_field: u32 = std.math.maxInt(u32);

/// Field id that stands for every element of an array, or of the memory a slice or pointer
/// reaches, so that writing an element leaves the origin of the slice or pointer itself alone.
pub const element_field: u32 = std.math.maxInt(u32) - 1;

/// The pseudo-field of an allocator that stands for the memory which it hands out. No field of a
/// program can have the name.
pub const allocated_name = "\x00allocated";
pub const allocated_field: u32 = std.math.maxInt(u32) - 2;

/// The name of `element_field` in the models of functions.
pub const element_name = "\x00element";

/// A chain of struct field names, each interned in `FieldNames`.
pub const FieldChain = struct {
    len: u8 = 0,
    names: [max_path_depth]u32 = @splat(0),

    pub fn of(name: u32) FieldChain {
        var out: FieldChain = .{ .len = 1 };
        out.names[0] = name;
        return out;
    }

    /// The chain extended by `name`, or null when it is already at `max_path_depth`.
    pub fn child(self: FieldChain, name: u32) ?FieldChain {
        if (self.len == max_path_depth) return null;
        var out = self;
        out.names[out.len] = name;
        out.len += 1;
        return out;
    }

    pub fn prefix(self: FieldChain, len: u8) FieldChain {
        var out: FieldChain = .{ .len = len };
        @memcpy(out.names[0..len], self.names[0..len]);
        return out;
    }

    /// True for the memory of an allocator. What the allocator itself points to tells nothing
    /// about that memory, so such a chain never stands for a shorter one or the reverse.
    pub fn isAllocated(self: FieldChain) bool {
        return self.len > 0 and self.names[self.len - 1] == allocated_field;
    }
};

/// A storage location tracked by the dataflow: a variable (`h`) or a field chain under it
/// (`h.inner.ptr`). For a pointer variable, the fields are those of its pointee.
pub const Path = struct {
    var_id: ids.VarId,
    fields: FieldChain = .{},

    pub fn root(var_id: ids.VarId) Path {
        return .{ .var_id = var_id };
    }

    pub fn prefix(self: Path, len: u8) Path {
        return .{ .var_id = self.var_id, .fields = self.fields.prefix(len) };
    }

    pub fn parent(self: Path) Path {
        return self.prefix(self.fields.len - 1);
    }

    /// True when `self` is `ancestor` or lies under it.
    pub fn isWithin(self: Path, ancestor: Path) bool {
        if (self.var_id != ancestor.var_id) return false;
        if (self.fields.len < ancestor.fields.len) return false;
        const len = ancestor.fields.len;
        return std.mem.eql(u32, self.fields.names[0..len], ancestor.fields.names[0..len]);
    }

    /// `self` extended by `rel`; `clamped` tells that the result was cut at `max_path_depth`.
    pub fn concat(self: Path, rel: FieldChain) struct { path: Path, clamped: bool } {
        var out = self;
        for (rel.names[0..rel.len]) |name| {
            out.fields = out.fields.child(name) orelse return .{ .path = out, .clamped = true };
        }
        return .{ .path = out, .clamped = false };
    }
};

/// The origin of one part of a value, at `rel` below the value itself. A value is described
/// by its own entry (empty `rel`) first, followed by entries for the fields that differ.
pub const FieldOrigin = struct {
    rel: FieldChain,
    origin: Origin,
    /// Merged into what the path already holds instead of replacing it, because the
    /// field chain was cut at `max_path_depth`.
    weak: bool = false,
};

/// Origins per storage path. The origin at a path without an entry is that of its nearest
/// ancestor with one (see `effective`). An entry of an unknown origin exists only where it hides a
/// known one; `normalize` drops the others, so that the state stays small.
pub const OriginState = struct {
    allocator: std.mem.Allocator,
    origins: std.AutoHashMap(Path, Origin),

    pub fn init(allocator: std.mem.Allocator) OriginState {
        return .{
            .allocator = allocator,
            .origins = std.AutoHashMap(Path, Origin).init(allocator),
        };
    }

    pub fn deinit(self: *OriginState) void {
        self.origins.deinit();
    }

    pub fn clone(self: *const OriginState) !OriginState {
        return .{ .allocator = self.allocator, .origins = try self.origins.clone() };
    }

    pub fn eql(self: *const OriginState, other: *const OriginState) bool {
        if (self.origins.count() != other.origins.count()) return false;
        var iter = self.origins.iterator();
        while (iter.next()) |entry| {
            const other_origin = other.origins.get(entry.key_ptr.*) orelse return false;
            if (!originEqual(entry.value_ptr.*, other_origin)) return false;
        }
        return true;
    }

    /// The origin of the pointers held directly at `path`, not counting fields with an
    /// entry of their own.
    pub fn effective(self: *const OriginState, path: Path) Origin {
        if (path.fields.isAllocated()) return self.origins.get(path) orelse Origin.unknown();
        var len = path.fields.len;
        while (true) : (len -= 1) {
            if (self.origins.get(path.prefix(len))) |origin| return inherited(origin, path, len);
            if (len == 0) return Origin.unknown();
        }
    }

    /// What `path` takes from the entry of its prefix of `len` fields. An element of a list or of
    /// other memory can point anywhere: the owner of the memory does not own it.
    fn inherited(origin: Origin, path: Path, len: u8) Origin {
        var result = origin;
        if (std.mem.indexOfScalar(u32, path.fields.names[len..path.fields.len], element_field) != null) result.owner = null;
        return result;
    }

    /// Appends what `storedBehind` tells, with the fields apart, placed at `rel`.
    pub fn appendStored(self: *const OriginState, path: Path, outer_len: u8, rel: FieldChain, out: *std.ArrayList(FieldOrigin)) !void {
        const first = out.items.len;
        try self.appendValue(path, rel, out);
        var origin = Origin.unknown();
        var len = path.fields.len;
        while (len > outer_len) : (len -= 1) {
            origin = inherited(self.origins.get(path.prefix(len)) orelse continue, path, len);
            break;
        }
        out.items[first].origin = origin;
    }

    /// The origin of what is stored in the memory that a pointer or slice at `path.prefix(outer_len)`
    /// reaches. The origin of the pointer tells where that memory lies, not what it holds, so only
    /// what was stored there counts.
    pub fn storedBehind(self: *const OriginState, path: Path, outer_len: u8) Origin {
        var result = Origin.unknown();
        var len = path.fields.len;
        while (len > outer_len) : (len -= 1) {
            if (self.origins.get(path.prefix(len))) |stored| {
                result = inherited(stored, path, len);
                break;
            }
            if (path.fields.isAllocated()) break;
        }
        var iter = self.origins.iterator();
        while (iter.next()) |entry| {
            if (entry.key_ptr.fields.len > path.fields.len and entry.key_ptr.isWithin(path)) {
                result = mergeOrigin(result, entry.value_ptr.*);
            }
        }
        return result;
    }

    /// The origin of the whole value at `path`: its own and that of every field under it.
    pub fn valueAt(self: *const OriginState, path: Path) Origin {
        var result = self.effective(path);
        var iter = self.origins.iterator();
        while (iter.next()) |entry| {
            if (entry.key_ptr.fields.len > path.fields.len and entry.key_ptr.isWithin(path)) {
                result = mergeOrigin(result, entry.value_ptr.*);
            }
        }
        return result;
    }

    /// The origin of the part `fields` of the value at `path`.
    pub fn partAt(self: *const OriginState, path: Path, fields: FieldChain) Origin {
        const part = path.concat(fields);
        // The place that a cut path names is not the memory of the allocator.
        if (part.clamped and fields.isAllocated()) return Origin.unknown();
        return self.valueAt(part.path);
    }

    pub fn tracksVar(self: *const OriginState, var_id: ids.VarId) bool {
        var iter = self.origins.keyIterator();
        while (iter.next()) |key| {
            if (key.var_id == var_id) return true;
        }
        return false;
    }

    /// Appends what the fields and elements of the value at `source` hold, placed below `rel`.
    pub fn appendFields(self: *const OriginState, source: Path, rel: FieldChain, out: *std.ArrayList(FieldOrigin)) !void {
        const first = out.items.len;
        try self.appendValue(source, rel, out);
        _ = out.orderedRemove(first);
        var kept = first;
        for (out.items[first..]) |part| {
            if (part.weak and part.rel.len == rel.len) continue;
            out.items[kept] = part;
            kept += 1;
        }
        out.shrinkRetainingCapacity(kept);
    }

    /// Appends the origins of the value at `source`, placed at `rel`.
    pub fn appendValue(self: *const OriginState, source: Path, rel: FieldChain, out: *std.ArrayList(FieldOrigin)) !void {
        try out.append(self.allocator, .{ .rel = rel, .origin = self.effective(source) });
        var iter = self.origins.iterator();
        while (iter.next()) |entry| {
            const key = entry.key_ptr.*;
            if (key.fields.len <= source.fields.len or !key.isWithin(source)) continue;
            var field_rel = rel;
            var weak = false;
            for (key.fields.names[source.fields.len..key.fields.len]) |name| {
                field_rel = field_rel.child(name) orelse {
                    weak = true;
                    break;
                };
            }
            if (weak and key.fields.isAllocated()) continue;
            try out.append(self.allocator, .{ .rel = field_rel, .origin = entry.value_ptr.*, .weak = weak });
        }
    }

    /// Replaces the value at `path` with `value`, dropping what any field under `path` held.
    pub fn assign(self: *OriginState, path: Path, value: []const FieldOrigin) !void {
        var to_remove: std.ArrayList(Path) = .empty;
        defer to_remove.deinit(self.allocator);
        var iter = self.origins.keyIterator();
        while (iter.next()) |key| {
            if (key.isWithin(path)) try to_remove.append(self.allocator, key.*);
        }
        for (to_remove.items) |key| {
            _ = self.origins.remove(key);
        }

        // Exact parts first: a part cut at `max_path_depth` can land on the path of an exact
        // one, and must join into it rather than be replaced by it.
        for ([_]bool{ false, true }) |joining| {
            for (value) |part| {
                const target = path.concat(part.rel);
                if (target.clamped and part.rel.isAllocated()) continue;
                if ((part.weak or target.clamped) != joining) continue;
                const origin = if (joining) mergeOrigin(self.effective(target.path), part.origin) else part.origin;
                try self.origins.put(target.path, origin);
            }
        }
        try self.normalize();
    }

    /// Joins `value` into what `path` already holds: the result of an assignment that may
    /// or may not have written this path.
    pub fn assignWeak(self: *OriginState, path: Path, value: []const FieldOrigin) !void {
        var written = try self.clone();
        defer written.deinit();
        try written.assign(path, value);
        try self.mergeWith(&written);
    }

    /// Pointwise join: every path takes the merge of its effective origin on both sides.
    pub fn mergeWith(self: *OriginState, other: *const OriginState) !void {
        var merged = OriginState.init(self.allocator);
        errdefer merged.deinit();

        inline for (.{ self, other }) |side| {
            var iter = side.origins.keyIterator();
            while (iter.next()) |key| {
                if (merged.origins.contains(key.*)) continue;
                try merged.origins.put(key.*, mergeOrigin(self.effective(key.*), other.effective(key.*)));
            }
        }
        try merged.normalize();

        self.origins.deinit();
        self.origins = merged.origins;
    }

    /// Drops entries that equal what their parent path already supplies.
    pub fn normalize(self: *OriginState) !void {
        var redundant: std.ArrayList(Path) = .empty;
        defer redundant.deinit(self.allocator);

        var iter = self.origins.iterator();
        while (iter.next()) |entry| {
            const key = entry.key_ptr.*;
            const supplied = if (key.fields.len == 0 or key.fields.isAllocated()) Origin.unknown() else self.effective(key.parent());
            // What is stored behind a pointer is told apart from where the pointer leads, also when
            // both lie in the same memory; see `storedBehind`.
            if (originEqual(entry.value_ptr.*, supplied) and supplied.kind == .unknown) try redundant.append(self.allocator, key);
        }
        for (redundant.items) |key| {
            _ = self.origins.remove(key);
        }
    }
};

/// A value that is not in a variable, such as the result of a call, or what one of several
/// alternatives gives.
pub const Value = struct {
    state: OriginState,
    is_set: bool = false,

    const place = Path.root(ids.varId(0));

    pub fn init(allocator: std.mem.Allocator) Value {
        return .{ .state = OriginState.init(allocator) };
    }

    pub fn deinit(self: *Value) void {
        self.state.deinit();
    }

    /// Joins an alternative in: each part takes the merge of what the alternatives have there.
    pub fn join(self: *Value, parts: []const FieldOrigin) !void {
        if (!self.is_set) {
            self.is_set = true;
            return self.state.assign(place, parts);
        }
        var other = OriginState.init(self.state.allocator);
        defer other.deinit();
        try other.assign(place, parts);
        try self.state.mergeWith(&other);
    }

    pub fn part(self: *const Value, fields: FieldChain) Origin {
        return self.state.partAt(place, fields);
    }

    /// The origin of the memory that the value, an allocator, hands out.
    pub fn allocated(self: *const Value) Origin {
        return self.state.effective(place.concat(.of(allocated_field)).path);
    }

    /// Appends what the fields and elements of the value hold, placed below `rel`.
    pub fn appendFields(self: *const Value, rel: FieldChain, out: *std.ArrayList(FieldOrigin)) !void {
        try self.state.appendFields(place, rel, out);
    }

    /// Appends the part `fields` of the value, placed at `rel`.
    pub fn appendPart(self: *const Value, fields: FieldChain, rel: FieldChain, out: *std.ArrayList(FieldOrigin)) !void {
        try self.state.appendValue(place.concat(fields).path, rel, out);
    }
};

/// Interns struct field names so paths can be compared by integer.
pub const FieldNames = struct {
    allocator: std.mem.Allocator,
    ids: std.StringHashMapUnmanaged(u32) = .empty,

    pub fn deinit(self: *FieldNames) void {
        self.ids.deinit(self.allocator);
    }

    pub fn intern(self: *FieldNames, name: []const u8) !u32 {
        if (std.mem.eql(u8, name, allocated_name)) return allocated_field;
        if (std.mem.eql(u8, name, element_name)) return element_field;
        const entry = try self.ids.getOrPut(self.allocator, name);
        if (!entry.found_existing) entry.value_ptr.* = @intCast(self.ids.count() - 1);
        return entry.value_ptr.*;
    }

    /// The id of `name`, or `untracked_field` when no path has used it yet.
    pub fn lookup(self: *const FieldNames, name: []const u8) u32 {
        if (std.mem.eql(u8, name, allocated_name)) return allocated_field;
        if (std.mem.eql(u8, name, element_name)) return element_field;
        return self.ids.get(name) orelse untracked_field;
    }
};

pub fn originEqual(a: Origin, b: Origin) bool {
    return a.kind == b.kind and a.token == b.token and a.owner == b.owner;
}

/// May-escape join: keeps any proven stack origin, otherwise preserves known safe origins. Two
/// origins of one kind keep the earlier token whatever their order, so that a loop which moves
/// origins between variables cannot alternate their tokens forever.
pub fn mergeOrigin(a: Origin, b: Origin) Origin {
    var merged: Origin = if (@intFromEnum(a.kind) > @intFromEnum(b.kind)) a else b;
    const token = earlierToken(a.token, b.token);
    if (a.kind == b.kind or merged.kind == .outliving) {
        merged.token = token;
    } else if (merged.kind == .heap and @min(@intFromEnum(a.kind), @intFromEnum(b.kind)) == @intFromEnum(OriginKind.static)) {
        merged = .{ .kind = .outliving, .token = token };
    }
    merged.owner = earlierOwner(a.owner, b.owner);
    return merged;
}

fn earlierOwner(a: ?ids.VarId, b: ?ids.VarId) ?ids.VarId {
    const a_owner = a orelse return b;
    const b_owner = b orelse return a;
    return if (ids.varIndex(a_owner) < ids.varIndex(b_owner)) a else b;
}

fn earlierToken(a: ?u32, b: ?u32) ?u32 {
    const a_token = a orelse return b;
    const b_token = b orelse return a;
    return @min(a_token, b_token);
}

test "assign joins a part cut at max_path_depth into the exact part on the same path" {
    var state = OriginState.init(std.testing.allocator);
    defer state.deinit();
    const target = Path{ .var_id = ids.varId(1), .fields = .{ .len = 3, .names = .{ 0, 1, 2, 0 } } };
    // A copy lists the parts of its source in hash-map order, so the deeper part may come first.
    const value = [_]FieldOrigin{
        .{ .rel = .{ .len = 2, .names = .{ 3, 4, 0, 0 } }, .origin = .{ .kind = .stack, .token = 7 } },
        .{ .rel = .{ .len = 1, .names = .{ 3, 0, 0, 0 } }, .origin = .{ .kind = .static, .token = 8 } },
    };
    try state.assign(target, &value);
    const landing = Path{ .var_id = ids.varId(1), .fields = .{ .len = 4, .names = .{ 0, 1, 2, 3 } } };
    try std.testing.expectEqual(OriginKind.stack, state.effective(landing).kind);
}

test "an element does not take the owner of the memory that it is in" {
    var state = OriginState.init(std.testing.allocator);
    defer state.deinit();
    const list = Path.root(ids.varId(1));
    try state.assign(list, &.{.{ .rel = .{}, .origin = .{ .kind = .heap, .token = 2, .owner = ids.varId(1) } }});
    try std.testing.expectEqual(ids.varId(1), state.effective(list).owner.?);
    const element = list.concat(FieldChain.of(element_field)).path;
    try std.testing.expectEqual(null, state.effective(element).owner);
    try state.assignWeak(element, &.{.{ .rel = .{}, .origin = .{ .kind = .heap, .token = 3, .owner = ids.varId(9) } }});
    try std.testing.expectEqual(ids.varId(9), state.effective(element).owner.?);
}

test "mergeOrigin is a join: a chain of merges gives one result in any order" {
    const all = [_]Origin{
        .unknown(),
        .{ .kind = .static, .token = 3 },
        .{ .kind = .static, .token = 9 },
        .{ .kind = .heap, .token = 4 },
        .{ .kind = .heap, .token = null },
        .{ .kind = .outliving, .token = 5 },
        .{ .kind = .stack, .token = 6 },
        .{ .kind = .stack, .token = 2 },
        .{ .kind = .unknown, .token = null, .owner = ids.varId(7) },
        .{ .kind = .heap, .token = 4, .owner = ids.varId(5) },
        .{ .kind = .static, .token = 3, .owner = ids.varId(7) },
    };
    for (all) |a| for (all) |b| for (all) |c| {
        const left = mergeOrigin(mergeOrigin(a, b), c);
        try std.testing.expect(originEqual(left, mergeOrigin(a, mergeOrigin(b, c))));
        try std.testing.expect(originEqual(left, mergeOrigin(left, a)));
    };
}

test "mergeOrigin does not depend on the order of its operands" {
    const pairs = [_][2]Origin{
        .{ .{ .kind = .stack, .token = 3 }, .{ .kind = .stack, .token = 9 } },
        .{ .{ .kind = .stack, .token = null }, .{ .kind = .stack, .token = 9 } },
        .{ .{ .kind = .static, .token = 3 }, .{ .kind = .static, .token = 9 } },
        .{ .{ .kind = .heap, .token = 3 }, .{ .kind = .heap, .token = 9 } },
    };
    for (pairs) |pair| {
        try std.testing.expect(originEqual(mergeOrigin(pair[0], pair[1]), mergeOrigin(pair[1], pair[0])));
    }
}

fn mergeRedundantStates(allocator: std.mem.Allocator) !void {
    var left = OriginState.init(allocator);
    defer left.deinit();
    var right = OriginState.init(allocator);
    defer right.deinit();
    try left.origins.put(Path.root(ids.varId(1)), .{ .kind = .stack, .token = 1 });
    // Not more than what the merged root supplies, so `normalize` has an entry to drop.
    try right.origins.put(.{ .var_id = ids.varId(2), .fields = .{ .len = 1 } }, .unknown());
    try left.mergeWith(&right);
}

test "mergeWith leaves its state owning a valid map when an allocation fails" {
    try std.testing.checkAllAllocationFailures(std.testing.allocator, mergeRedundantStates, .{});
}
