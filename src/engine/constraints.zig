const std = @import("std");
const ids = @import("../ids.zig");
const AbstractValue = @import("value.zig").AbstractValue;
const Environment = @import("env.zig").Environment;
const Unnamed = @import("analysis/scopes.zig").Unnamed;
const Change = @import("../semantic/unseen_writes.zig").Change;
const VarId = ids.VarId;

/// A comparison of two states goes through their constraints, so without a limit the work for a function would
/// grow with the square of the number of its checks. A full set takes no new constraint. It must not
/// drop an old one for it: a join would bring that back, and a loop would not converge.
const max_constraints: usize = 50;

/// The variables that can have new values, and how sure that is.
pub const ChangedVars = std.AutoHashMapUnmanaged(VarId, Change);

/// Comparison operator for constraints.
pub const CompareOp = enum {
    eq, // ==
    ne, // !=
    lt, // <
    le, // <=
    gt, // >
    ge, // >=

    /// The operator with the operands swapped: `a < b` is `b > a`.
    pub fn flip(self: CompareOp) CompareOp {
        return switch (self) {
            .eq => .eq,
            .ne => .ne,
            .lt => .gt,
            .le => .ge,
            .gt => .lt,
            .ge => .le,
        };
    }

    pub fn negate(self: CompareOp) CompareOp {
        return switch (self) {
            .eq => .ne,
            .ne => .eq,
            .lt => .ge,
            .le => .gt,
            .gt => .le,
            .ge => .lt,
        };
    }
};

/// The orders of two values that a set of comparisons leaves possible.
const Order = packed struct(u3) {
    less: bool,
    equal: bool,
    greater: bool,

    fn of(op: CompareOp) Order {
        return switch (op) {
            .eq => .{ .less = false, .equal = true, .greater = false },
            .ne => .{ .less = true, .equal = false, .greater = true },
            .lt => .{ .less = true, .equal = false, .greater = false },
            .le => .{ .less = true, .equal = true, .greater = false },
            .gt => .{ .less = false, .equal = false, .greater = true },
            .ge => .{ .less = false, .equal = true, .greater = true },
        };
    }

    fn both(self: Order, other: Order) Order {
        return @bitCast(@as(u3, @bitCast(self)) & @as(u3, @bitCast(other)));
    }

    fn isImpossible(self: Order) bool {
        return @as(u3, @bitCast(self)) == 0;
    }

    /// Null when every order is possible, so there is nothing to say.
    fn toOp(self: Order) ?CompareOp {
        return switch (@as(u3, @bitCast(self))) {
            @as(u3, @bitCast(of(.eq))) => .eq,
            @as(u3, @bitCast(of(.ne))) => .ne,
            @as(u3, @bitCast(of(.lt))) => .lt,
            @as(u3, @bitCast(of(.le))) => .le,
            @as(u3, @bitCast(of(.gt))) => .gt,
            @as(u3, @bitCast(of(.ge))) => .ge,
            7 => null,
            0 => unreachable, // the callers handle an impossible order first
        };
    }
};

/// A constraint on a variable's value.
/// Constraints are used to track path conditions from branch expressions.
pub const Constraint = union(enum) {
    /// Variable compared to an integer value: var <op> value
    int_compare: struct {
        var_id: VarId,
        op: CompareOp,
        value: i64,
    },
    /// Variable compared to null: var == null or var != null
    null_check: struct {
        var_id: VarId,
        is_null: bool, // true = var is null, false = var is non-null
        /// The check was about a value that shares its id with other values, such as an element
        /// of an array, or about a variable that can have changed since. It counts as a guard, but
        /// it contradicts nothing. Only "not null" is kept in this way.
        weak: bool = false,
    },
    /// Variable compared to another variable: var1 <op> var2
    var_compare: struct {
        var1_id: VarId,
        op: CompareOp,
        var2_id: VarId,
    },
    /// Variable expected to be a boolean value: var == true or var == false
    bool_check: struct {
        var_id: VarId,
        expected: bool, // true = var must be true, false = var must be false
    },
    /// Variable compared to an enum literal: var == .name or var != .name
    tag_check: TagCheck,
    /// Literal boolean constraint: always satisfiable (true) or never satisfiable (false).
    /// Used for literal `true`/`false` conditions to enable proper branch pruning.
    literal_bool: struct {
        value: bool, // true = always satisfiable, false = never satisfiable
    },

    pub const TagCheck = struct {
        var_id: VarId,
        /// `tagId` of the name.
        tag: u64,
        is: bool,
        /// The name is a field of the enum or union that is the declared type of the variable, so
        /// the variable cannot have another field at the same time. Two names that are not known
        /// to be fields can stand for the same value, as with `const default: Mode = .fast;`.
        is_field: bool,
    };

    pub fn eql(self: Constraint, other: Constraint) bool {
        return switch (self) {
            .int_compare => |ic1| switch (other) {
                .int_compare => |ic2| ic1.var_id == ic2.var_id and ic1.op == ic2.op and ic1.value == ic2.value,
                else => false,
            },
            .null_check => |nc1| switch (other) {
                .null_check => |nc2| nc1.var_id == nc2.var_id and nc1.is_null == nc2.is_null and nc1.weak == nc2.weak,
                else => false,
            },
            .var_compare => |vc1| switch (other) {
                .var_compare => |vc2| vc1.var1_id == vc2.var1_id and vc1.op == vc2.op and vc1.var2_id == vc2.var2_id,
                else => false,
            },
            .bool_check => |bc1| switch (other) {
                .bool_check => |bc2| bc1.var_id == bc2.var_id and bc1.expected == bc2.expected,
                else => false,
            },
            .tag_check => |tc1| switch (other) {
                .tag_check => |tc2| tc1.var_id == tc2.var_id and tc1.tag == tc2.tag and tc1.is == tc2.is and tc1.is_field == tc2.is_field,
                else => false,
            },
            .literal_bool => |lb1| switch (other) {
                .literal_bool => |lb2| lb1.value == lb2.value,
                else => false,
            },
        };
    }

    pub fn hash(self: Constraint) u64 {
        var hasher = std.hash.Wyhash.init(0);
        const tag_byte: u8 = switch (self) {
            .int_compare => 0,
            .null_check => 1,
            .var_compare => 2,
            .bool_check => 3,
            .literal_bool => 4,
            .tag_check => 5,
        };
        hasher.update(&[_]u8{tag_byte});
        switch (self) {
            .int_compare => |ic| {
                const var_id = ids.varIndex(ic.var_id);
                hasher.update(std.mem.asBytes(&var_id));
                hasher.update(std.mem.asBytes(&ic.op));
                hasher.update(std.mem.asBytes(&ic.value));
            },
            .null_check => |nc| {
                const var_id = ids.varIndex(nc.var_id);
                hasher.update(std.mem.asBytes(&var_id));
                hasher.update(&[_]u8{ @intFromBool(nc.is_null), @intFromBool(nc.weak) });
            },
            .var_compare => |vc| {
                const var1_id = ids.varIndex(vc.var1_id);
                const var2_id = ids.varIndex(vc.var2_id);
                hasher.update(std.mem.asBytes(&var1_id));
                hasher.update(std.mem.asBytes(&vc.op));
                hasher.update(std.mem.asBytes(&var2_id));
            },
            .bool_check => |bc| {
                const var_id = ids.varIndex(bc.var_id);
                hasher.update(std.mem.asBytes(&var_id));
                hasher.update(&[_]u8{if (bc.expected) 1 else 0});
            },
            .tag_check => |tc| {
                const var_id = ids.varIndex(tc.var_id);
                hasher.update(std.mem.asBytes(&var_id));
                hasher.update(std.mem.asBytes(&tc.tag));
                hasher.update(&[_]u8{ @intFromBool(tc.is), @intFromBool(tc.is_field) });
            },
            .literal_bool => |lb| {
                hasher.update(&[_]u8{if (lb.value) 1 else 0});
            },
        }
        return hasher.final();
    }

    /// Create an integer comparison constraint.
    pub fn intCompare(var_id: VarId, op: CompareOp, value: i64) Constraint {
        return .{ .int_compare = .{ .var_id = var_id, .op = op, .value = value } };
    }

    /// Create a null check constraint.
    pub fn nullCheck(var_id: VarId, is_null: bool) Constraint {
        return .{ .null_check = .{ .var_id = var_id, .is_null = is_null } };
    }

    /// A weak check that a variable is not null.
    pub fn guard(var_id: VarId) Constraint {
        return .{ .null_check = .{ .var_id = var_id, .is_null = false, .weak = true } };
    }

    /// Create a variable comparison constraint.
    pub fn varCompare(var1_id: VarId, op: CompareOp, var2_id: VarId) Constraint {
        return .{ .var_compare = .{ .var1_id = var1_id, .op = op, .var2_id = var2_id } };
    }

    /// Create a boolean check constraint.
    pub fn boolCheck(var_id: VarId, expected: bool) Constraint {
        return .{ .bool_check = .{ .var_id = var_id, .expected = expected } };
    }

    pub fn tagId(name: []const u8) u64 {
        return std.hash.Wyhash.hash(0, name);
    }

    /// Create a literal boolean constraint for compile-time known conditions.
    /// Use this for literal `true`/`false` to enable proper branch pruning.
    pub fn literalBool(value: bool) Constraint {
        return .{ .literal_bool = .{ .value = value } };
    }

    /// The variables whose values the constraint describes.
    pub fn variables(self: Constraint) [2]?VarId {
        return switch (self) {
            .int_compare => |ic| .{ ic.var_id, null },
            .null_check => |nc| .{ nc.var_id, null },
            .var_compare => |vc| .{ vc.var1_id, vc.var2_id },
            .bool_check => |bc| .{ bc.var_id, null },
            .tag_check => |tc| .{ tc.var_id, null },
            .literal_bool => .{ null, null },
        };
    }

    /// Whether the constraint relates the rounds of a loop to a length. A call that can change the
    /// length, but of which nothing shows that it does, leaves it, as it leaves a null check.
    pub fn isAboutRounds(self: Constraint) bool {
        for (self.variables()) |variable| if (ids.isRoundVar(variable orelse continue)) return true;
        return false;
    }

    /// True when the constraint describes the value of the variable.
    pub fn mentions(self: Constraint, var_id: VarId) bool {
        for (self.variables()) |variable| {
            if (variable == var_id) return true;
        }
        return false;
    }

    /// True when only a value that is not null satisfies the constraint.
    pub fn impliesNonNull(self: Constraint) bool {
        return switch (self) {
            .int_compare => |ic| ic.op != .ne,
            .null_check => |nc| !nc.is_null,
            .bool_check => true,
            .tag_check => |tc| tc.is,
            .var_compare, .literal_bool => false,
        };
    }

    /// Get the negation of this constraint (for else branches).
    pub fn negate(self: Constraint) Constraint {
        return switch (self) {
            .int_compare => |ic| .{ .int_compare = .{
                .var_id = ic.var_id,
                .op = ic.op.negate(),
                .value = ic.value,
            } },
            .null_check => |nc| .{ .null_check = .{
                .var_id = nc.var_id,
                .is_null = !nc.is_null,
                .weak = nc.weak,
            } },
            .var_compare => |vc| .{ .var_compare = .{
                .var1_id = vc.var1_id,
                .op = vc.op.negate(),
                .var2_id = vc.var2_id,
            } },
            .bool_check => |bc| .{ .bool_check = .{
                .var_id = bc.var_id,
                .expected = !bc.expected,
            } },
            .tag_check => |tc| .{ .tag_check = .{
                .var_id = tc.var_id,
                .tag = tc.tag,
                .is = !tc.is,
                .is_field = tc.is_field,
            } },
            .literal_bool => |lb| .{ .literal_bool = .{
                .value = !lb.value,
            } },
        };
    }
};

/// The limits that comparisons put on an integer. A null end has no limit.
pub const Range = struct {
    min: ?i64 = null,
    max: ?i64 = null,

    fn single(value: i64) Range {
        return .{ .min = value, .max = value };
    }

    fn fromValue(value: AbstractValue) Range {
        return switch (value) {
            .concrete_int => |v| single(v),
            .int_range => |r| .{ .min = r.min, .max = r.max },
            .unknown, .null_val, .non_null, .concrete_bool => .{},
        };
    }

    pub fn isSingle(self: Range, value: i64) bool {
        return self.min == value and self.max == value;
    }

    pub fn isEmpty(self: Range) bool {
        return self.min != null and self.max != null and self.min.? > self.max.?;
    }

    pub fn contains(self: Range, value: i64) bool {
        if (self.min) |min| if (value < min) return false;
        if (self.max) |max| if (value > max) return false;
        return true;
    }

    fn both(self: Range, other: Range) Range {
        return .{
            .min = if (self.min) |a| (if (other.min) |b| @max(a, b) else a) else other.min,
            .max = if (self.max) |a| (if (other.max) |b| @min(a, b) else a) else other.max,
        };
    }

    /// The smallest range that holds both.
    pub fn hull(self: Range, other: Range) Range {
        return .{
            .min = if (self.min != null and other.min != null) @min(self.min.?, other.min.?) else null,
            .max = if (self.max != null and other.max != null) @max(self.max.?, other.max.?) else null,
        };
    }

    fn holds(self: Range, other: Range) bool {
        if (self.min) |min| if (other.min == null or other.min.? < min) return false;
        if (self.max) |max| if (other.max == null or other.max.? > max) return false;
        return true;
    }

    /// The orders that a value of `self` and a value of `other` can have.
    fn orders(self: Range, other: Range) Order {
        return .{
            .less = self.min == null or other.max == null or self.min.? < other.max.?,
            .equal = !self.both(other).isEmpty(),
            .greater = self.max == null or other.min == null or self.max.? > other.min.?,
        };
    }

    /// The part of `self` whose values can stand in `order` to a value of `other`.
    fn limitedBy(self: Range, order: Order, other: Range) Range {
        var limit: Range = .{};
        if (!order.greater) limit.max = if (other.max) |max| (if (order.equal) max else std.math.sub(i64, max, 1) catch null) else null;
        if (!order.less) limit.min = if (other.min) |min| (if (order.equal) min else std.math.add(i64, min, 1) catch null) else null;
        return self.both(limit);
    }
};

/// The path conditions: a set of constraints that all hold on a path.
///
/// The set is in a canonical form, so that the same knowledge gives the same set. Each variable
/// has at most one null check and one bool check. The comparisons of a variable with integers are
/// one `eq`, or at most one `ge` and one `le` with an `ne` for each excluded value between them.
/// Each pair of variables has at most one comparison. The limits in the set are limits of the
/// source, never computed ones, so a loop cannot make new ones without end.
pub const ConstraintManager = struct {
    constraints: std.ArrayList(Constraint),
    allocator: std.mem.Allocator,
    /// Set when a constraint was added that contradicts the others.
    has_contradiction: bool,

    pub fn init(allocator: std.mem.Allocator) ConstraintManager {
        return .{
            .constraints = .empty,
            .allocator = allocator,
            .has_contradiction = false,
        };
    }

    pub fn deinit(self: *ConstraintManager) void {
        self.constraints.deinit(self.allocator);
    }

    pub fn clone(self: *const ConstraintManager) std.mem.Allocator.Error!ConstraintManager {
        return .{
            .constraints = try self.constraints.clone(self.allocator),
            .allocator = self.allocator,
            .has_contradiction = self.has_contradiction,
        };
    }

    pub fn addConstraint(self: *ConstraintManager, constraint: Constraint) !void {
        switch (constraint) {
            .literal_bool => |literal| if (!literal.value) {
                self.has_contradiction = true;
            },
            .null_check => |check| try self.addNullCheck(check),
            .bool_check => |check| {
                for (self.constraints.items) |existing| switch (existing) {
                    .bool_check => |known| if (known.var_id == check.var_id) {
                        if (known.expected != check.expected) self.has_contradiction = true;
                        return;
                    },
                    else => {},
                };
                try self.addValueConstraint(check.var_id, constraint);
            },
            .tag_check => |check| try self.addTagCheck(check),
            .int_compare => |comparison| try self.addIntCompare(comparison.var_id, comparison.op, comparison.value),
            .var_compare => |comparison| try self.addVarCompare(comparison.var1_id, comparison.op, comparison.var2_id),
        }
    }

    fn addNullCheck(self: *ConstraintManager, check: @FieldType(Constraint, "null_check")) !void {
        // That one of several values with the same id is null says nothing about the others.
        if (check.weak and check.is_null) return;
        for (self.constraints.items) |*existing| {
            if (!existing.mentions(check.var_id)) continue;
            if (existing.* == .null_check) {
                const known = &existing.null_check;
                if (check.weak) return;
                if (!known.weak and known.is_null != check.is_null) self.has_contradiction = true;
                known.* = check;
                return;
            }
            if (existing.impliesNonNull()) {
                if (check.is_null) self.has_contradiction = true;
                return;
            }
        }
        try self.append(.{ .null_check = check });
    }

    fn append(self: *ConstraintManager, constraint: Constraint) !void {
        if (self.constraints.items.len >= max_constraints) return;
        try self.constraints.append(self.allocator, constraint);
    }

    /// Adds that a variable was not null, because it had a value. Most such variables are not
    /// optional at all, so these guards leave half of the set to the checks in the source.
    pub fn addGuardForValue(self: *ConstraintManager, var_id: VarId) !void {
        if (self.constraints.items.len >= max_constraints / 2) return;
        try self.addConstraint(Constraint.guard(var_id));
    }

    /// Whether the only thing that is known about the variable is that it was not null before code
    /// ran that can change it.
    pub fn hasWeakGuard(self: *const ConstraintManager, var_id: VarId) bool {
        return self.has(Constraint.guard(var_id));
    }

    /// Appends a constraint on the value of a variable. When only a value that is not null
    /// satisfies it, a null check of the variable says nothing more.
    fn addValueConstraint(self: *ConstraintManager, var_id: VarId, constraint: Constraint) !void {
        if (constraint.impliesNonNull()) {
            for (self.constraints.items, 0..) |existing, i| switch (existing) {
                .null_check => |known| if (known.var_id == var_id) {
                    if (known.is_null) self.has_contradiction = true;
                    _ = self.constraints.orderedRemove(i);
                    break;
                },
                else => {},
            };
        }
        try self.append(constraint);
    }

    fn addTagCheck(self: *ConstraintManager, check: Constraint.TagCheck) !void {
        for (self.constraints.items) |existing| switch (existing) {
            .tag_check => |known| {
                if (known.var_id != check.var_id) continue;
                if (known.tag == check.tag) {
                    if (known.is != check.is) self.has_contradiction = true;
                    return;
                }
                if (!known.is or !known.is_field or !check.is_field) continue;
                if (check.is) self.has_contradiction = true;
                return;
            },
            else => {},
        };
        if (check.is and check.is_field) {
            var kept: usize = 0;
            for (self.constraints.items) |existing| {
                if (existing == .tag_check and existing.tag_check.var_id == check.var_id and existing.tag_check.is_field) continue;
                self.constraints.items[kept] = existing;
                kept += 1;
            }
            self.constraints.shrinkRetainingCapacity(kept);
        }
        try self.addValueConstraint(check.var_id, .{ .tag_check = check });
    }

    fn addIntCompare(self: *ConstraintManager, var_id: VarId, op: CompareOp, value: i64) !void {
        var range = self.rangeOf(var_id);
        switch (op) {
            .eq => range = range.both(.single(value)),
            .ne => {
                if (!range.contains(value) or self.excludes(var_id, value)) return;
                if (range.min != null and range.max != null and range.min.? == range.max.?) {
                    self.has_contradiction = true;
                    return;
                }
            },
            // A limit beyond 64 bits cannot be written down; a `u64` can pass it.
            .gt => range = range.both(.{ .min = std.math.add(i64, value, 1) catch return }),
            .ge => range = range.both(.{ .min = value }),
            .lt => range = range.both(.{ .max = std.math.sub(i64, value, 1) catch return }),
            .le => range = range.both(.{ .max = value }),
        }

        // An excluded value at the end of the range moves the end.
        const is_new_exclusion = op == .ne;
        while (range.min) |min| {
            const excluded = self.excludes(var_id, min) or (is_new_exclusion and min == value);
            if (!excluded or range.isEmpty()) break;
            range.min = std.math.add(i64, min, 1) catch break;
        }
        while (range.max) |max| {
            const excluded = self.excludes(var_id, max) or (is_new_exclusion and max == value);
            if (!excluded or range.isEmpty()) break;
            range.max = std.math.sub(i64, max, 1) catch break;
        }
        if (range.isEmpty()) {
            self.has_contradiction = true;
            return;
        }

        const is_single = range.min != null and range.max != null and range.min.? == range.max.?;
        var kept: usize = 0;
        for (self.constraints.items) |existing| {
            if (existing == .int_compare and existing.int_compare.var_id == var_id) {
                const comparison = existing.int_compare;
                if (comparison.op != .ne or is_single or !range.contains(comparison.value)) continue;
            }
            self.constraints.items[kept] = existing;
            kept += 1;
        }
        self.constraints.shrinkRetainingCapacity(kept);

        if (is_single) {
            return self.addValueConstraint(var_id, Constraint.intCompare(var_id, .eq, range.min.?));
        }
        if (range.min) |min| try self.addValueConstraint(var_id, Constraint.intCompare(var_id, .ge, min));
        if (range.max) |max| try self.addValueConstraint(var_id, Constraint.intCompare(var_id, .le, max));
        if (is_new_exclusion and range.contains(value)) {
            try self.append(Constraint.intCompare(var_id, .ne, value));
        }
    }

    fn addVarCompare(self: *ConstraintManager, var1_id: VarId, op: CompareOp, var2_id: VarId) !void {
        if (var1_id == var2_id) {
            if (!Order.of(op).equal) self.has_contradiction = true;
            return;
        }
        const in_order = ids.varIndex(var1_id) < ids.varIndex(var2_id);
        const first = if (in_order) var1_id else var2_id;
        const second = if (in_order) var2_id else var1_id;
        const order = Order.of(if (in_order) op else op.flip());

        for (self.constraints.items) |*existing| switch (existing.*) {
            .var_compare => |*known| if (known.var1_id == first and known.var2_id == second) {
                const combined = Order.of(known.op).both(order);
                if (combined.isImpossible()) {
                    self.has_contradiction = true;
                } else {
                    known.op = combined.toOp() orelse unreachable; // `both` never allows more
                }
                return;
            },
            else => {},
        };
        const canonical_op = order.toOp() orelse unreachable; // every operator rules out an order
        try self.append(Constraint.varCompare(first, canonical_op, second));
    }

    /// The limits that the comparisons with integers put on the variable.
    pub fn rangeOf(self: *const ConstraintManager, var_id: VarId) Range {
        var range: Range = .{};
        for (self.constraints.items) |constraint| switch (constraint) {
            .int_compare => |comparison| {
                if (comparison.var_id != var_id) continue;
                switch (comparison.op) {
                    .eq => return .single(comparison.value),
                    .ge => range.min = comparison.value,
                    .le => range.max = comparison.value,
                    .ne => {},
                    .gt, .lt => unreachable, // stored as `ge` and `le`
                }
            },
            else => {},
        };
        return range;
    }

    /// True when the variable is known not to be `value`, though its range holds it.
    pub fn excludes(self: *const ConstraintManager, var_id: VarId, value: i64) bool {
        for (self.constraints.items) |constraint| {
            if (constraint.eql(Constraint.intCompare(var_id, .ne, value))) return true;
        }
        return false;
    }

    /// The limits of the variable from its value in `env`, from its comparisons with integers and,
    /// one step away, from its comparisons with other variables.
    pub fn knownRange(self: *const ConstraintManager, var_id: VarId, env: *const Environment) Range {
        return self.rangeFromRelations(var_id, env, .without_rounds);
    }

    /// Every loop has a path where it ends at once. That is no reason to think that its input is
    /// empty, so a relation to the rounds of a loop only tells which paths exclude each other.
    fn rangeFromRelations(self: *const ConstraintManager, var_id: VarId, env: *const Environment, relations: enum { all, without_rounds }) Range {
        var range = self.directRange(var_id, env);
        for (self.constraints.items) |constraint| switch (constraint) {
            .var_compare => |comparison| {
                if (relations == .without_rounds and constraint.isAboutRounds()) continue;
                if (comparison.var1_id == var_id) {
                    range = range.limitedBy(.of(comparison.op), self.directRange(comparison.var2_id, env));
                } else if (comparison.var2_id == var_id) {
                    range = range.limitedBy(.of(comparison.op.flip()), self.directRange(comparison.var1_id, env));
                }
            },
            else => {},
        };
        return range;
    }

    /// What the value of the variable and the checks of the variable itself say.
    pub fn directRange(self: *const ConstraintManager, var_id: VarId, env: *const Environment) Range {
        const from_value: Range = if (env.get(var_id)) |value| .fromValue(value) else .{};
        return from_value.both(self.rangeOf(var_id));
    }

    /// How the value of `var1_id` relates to that of `var2_id`; null when nothing is known.
    pub fn relation(self: *const ConstraintManager, var1_id: VarId, var2_id: VarId) ?CompareOp {
        if (var1_id == var2_id) return .eq;
        for (self.constraints.items) |constraint| switch (constraint) {
            .var_compare => |comparison| {
                if (comparison.var1_id == var1_id and comparison.var2_id == var2_id) return comparison.op;
                if (comparison.var1_id == var2_id and comparison.var2_id == var1_id) return comparison.op.flip();
            },
            else => {},
        };
        return null;
    }

    /// True when a check proved that the variable is not null, also when the check is weak.
    pub fn provesNonNull(self: *const ConstraintManager, var_id: VarId) bool {
        for (self.constraints.items) |constraint| {
            if (constraint.mentions(var_id) and constraint.impliesNonNull()) return true;
        }
        return false;
    }

    pub fn mentions(self: *const ConstraintManager, var_id: VarId) bool {
        for (self.constraints.items) |constraint| if (constraint.mentions(var_id)) return true;
        return false;
    }

    fn isOnlyAbout(constraint: Constraint, unnamed: Unnamed) bool {
        var is_about_variable = false;
        for (constraint.variables()) |variable| if (unnamed.endsRelationsOf(variable orelse continue)) return true;
        for (constraint.variables()) |variable| {
            if (!unnamed.contains(variable orelse continue)) return false;
            is_about_variable = true;
        }
        return is_about_variable;
    }

    /// What the relations of the variables of `unnamed` say about other variables. Behind
    /// `if (i >= n or i < 4) return;`, `n` is more than 4, also when `i` ends. Only a limit that rules
    /// out zero counts: one that allows it would be taken for a check of the source.
    pub fn boundsThrough(self: *const ConstraintManager, unnamed: Unnamed, env: *const Environment, allocator: std.mem.Allocator) std.mem.Allocator.Error!std.ArrayList(Constraint) {
        var bounds: std.ArrayList(Constraint) = .empty;
        errdefer bounds.deinit(allocator);
        for (self.constraints.items) |constraint| {
            if (constraint != .var_compare or constraint.isAboutRounds()) continue;
            const comparison = constraint.var_compare;
            const ends_first = unnamed.contains(comparison.var1_id);
            if (ends_first == unnamed.contains(comparison.var2_id)) continue;
            const ended = if (ends_first) comparison.var1_id else comparison.var2_id;
            const other = if (ends_first) comparison.var2_id else comparison.var1_id;
            const op = if (ends_first) comparison.op.flip() else comparison.op;
            const limits = (Range{}).limitedBy(.of(op), self.directRange(ended, env));
            if (op == .eq and self.excludes(ended, 0)) try bounds.append(allocator, Constraint.intCompare(other, .ne, 0));
            if (limits.min) |min| if (min > 0) try bounds.append(allocator, Constraint.intCompare(other, .ge, min));
            if (limits.max) |max| if (max < 0) try bounds.append(allocator, Constraint.intCompare(other, .le, max));
        }
        return bounds;
    }

    pub fn isOnlyAboutAny(self: *const ConstraintManager, unnamed: Unnamed) bool {
        for (self.constraints.items) |constraint| if (isOnlyAbout(constraint, unnamed)) return true;
        return false;
    }

    pub fn removeAllAbout(self: *ConstraintManager, unnamed: Unnamed) void {
        var kept: usize = 0;
        for (self.constraints.items) |constraint| {
            if (isOnlyAbout(constraint, unnamed)) continue;
            self.constraints.items[kept] = constraint;
            kept += 1;
        }
        self.constraints.shrinkRetainingCapacity(kept);
    }

    /// Removes the constraints that mention the variable. A constraint describes the value that
    /// the variable had when the condition ran, so it says nothing once the variable is assigned.
    /// A contradiction that was found before stays: the path was already infeasible when it
    /// reached the assignment.
    pub fn removeConstraintsOn(self: *ConstraintManager, var_id: VarId) void {
        var kept: usize = 0;
        for (self.constraints.items) |constraint| {
            if (constraint.mentions(var_id)) continue;
            self.constraints.items[kept] = constraint;
            kept += 1;
        }
        self.constraints.shrinkRetainingCapacity(kept);
    }

    /// Removes what the constraints say about the variables of `changed`. That a variable is not
    /// null stays as a weak check: most code between a check and an unwrap leaves the optional as
    /// it is. A null check of a variable that is not known to change stays as it is.
    pub fn weakenConstraintsOn(self: *ConstraintManager, changed: *const ChangedVars) void {
        var kept: usize = 0;
        for (self.constraints.items) |constraint| {
            var change: Change = .never;
            var changed_var: VarId = undefined;
            for (constraint.variables()) |variable| {
                const var_id = variable orelse continue;
                const of_variable = changed.get(var_id) orelse continue;
                if (@intFromEnum(of_variable) <= @intFromEnum(change)) continue;
                change = of_variable;
                changed_var = var_id;
            }
            const left: Constraint = switch (change) {
                .never => constraint,
                .unknown => if (constraint == .null_check)
                    constraint
                else if (constraint.impliesNonNull())
                    Constraint.nullCheck(changed_var, false)
                else
                    continue,
                .possible => if (constraint.isAboutRounds())
                    constraint
                else if (constraint.impliesNonNull())
                    Constraint.guard(changed_var)
                else
                    continue,
            };
            for (self.constraints.items[0..kept]) |existing| {
                if (existing.eql(left)) break;
            } else {
                self.constraints.items[kept] = left;
                kept += 1;
            }
        }
        self.constraints.shrinkRetainingCapacity(kept);
    }

    /// Removes what the constraints say about the pointee of the pointers in `pointers`. A null
    /// check is about the pointer itself.
    pub fn removePointeeConstraints(self: *ConstraintManager, pointers: *const std.AutoHashMapUnmanaged(VarId, void)) void {
        var kept: usize = 0;
        for (self.constraints.items) |constraint| {
            const pointee_var: ?VarId = switch (constraint) {
                .int_compare => |ic| ic.var_id,
                .bool_check => |bc| bc.var_id,
                .tag_check => |tc| tc.var_id,
                .null_check, .var_compare, .literal_bool => null,
            };
            if (pointee_var) |var_id| if (pointers.contains(var_id)) continue;
            self.constraints.items[kept] = constraint;
            kept += 1;
        }
        self.constraints.shrinkRetainingCapacity(kept);
    }

    /// True when no value that the current constraints and `env` allow satisfies `constraint`.
    pub fn contradicts(self: *const ConstraintManager, constraint: Constraint, env: *const Environment) bool {
        if (!self.agreesWithValues(constraint, env)) return true;
        switch (constraint) {
            .int_compare => |ic| {
                if (constraint.impliesNonNull() and self.isKnownNull(ic.var_id)) return true;
                const range = self.knownRange(ic.var_id, env);
                return switch (ic.op) {
                    .eq => !range.contains(ic.value) or self.excludes(ic.var_id, ic.value),
                    .ne => range.isSingle(ic.value),
                    .lt => !range.orders(.single(ic.value)).less,
                    .gt => !range.orders(.single(ic.value)).greater,
                    .le => range.both(.{ .max = ic.value }).isEmpty(),
                    .ge => range.both(.{ .min = ic.value }).isEmpty(),
                };
            },
            .null_check => |nc| {
                if (nc.weak) return false;
                for (self.constraints.items) |known| {
                    if (!known.mentions(nc.var_id)) continue;
                    if (known == .null_check and known.null_check.weak) continue;
                    if (nc.is_null and known.impliesNonNull()) return true;
                    if (!nc.is_null and known == .null_check and known.null_check.is_null) return true;
                }
                return false;
            },
            .bool_check => |bc| {
                for (self.constraints.items) |known| {
                    if (known == .bool_check and known.bool_check.var_id == bc.var_id and known.bool_check.expected != bc.expected) return true;
                }
                return self.isKnownNull(bc.var_id);
            },
            .tag_check => |tc| {
                for (self.constraints.items) |known| {
                    if (known != .tag_check or known.tag_check.var_id != tc.var_id) continue;
                    const check = known.tag_check;
                    if (check.tag == tc.tag and check.is != tc.is) return true;
                    if (check.tag != tc.tag and check.is and tc.is and check.is_field and tc.is_field) return true;
                }
                return tc.is and self.isKnownNull(tc.var_id);
            },
            .var_compare => |vc| {
                const known = self.relation(vc.var1_id, vc.var2_id) orelse return false;
                return Order.of(known).both(.of(vc.op)).isImpossible();
            },
            .literal_bool => return false,
        }
    }

    pub fn isKnownNull(self: *const ConstraintManager, var_id: VarId) bool {
        return self.has(Constraint.nullCheck(var_id, true));
    }

    /// Check if the current constraint set is satisfiable.
    /// Returns false if there's a definite contradiction.
    pub fn isSatisfiable(self: *const ConstraintManager, env: *const Environment) bool {
        if (self.has_contradiction) return false;
        for (self.constraints.items) |constraint| {
            if (!self.agreesWithValues(constraint, env)) return false;
        }
        return true;
    }

    /// Whether the variable cannot have the value of the other one, as after `if (s.len == 0) return;`.
    fn excludesValueOf(self: *const ConstraintManager, var_id: VarId, other_id: VarId, env: *const Environment) bool {
        const other = self.directRange(other_id, env);
        const value = other.min orelse return false;
        return other.isSingle(value) and self.excludes(var_id, value);
    }

    fn agreesWithValues(self: *const ConstraintManager, constraint: Constraint, env: *const Environment) bool {
        switch (constraint) {
            .int_compare => |ic| {
                const value = env.get(ic.var_id) orelse return true;
                return isValueCompatibleWithIntConstraint(value, ic.op, ic.value);
            },
            .null_check => |nc| {
                if (nc.weak) return true;
                const value = env.get(nc.var_id) orelse return true;
                return isValueCompatibleWithNullCheck(value, nc.is_null);
            },
            .bool_check => |bc| {
                const value = env.get(bc.var_id) orelse return true;
                return isValueCompatibleWithBoolCheck(value, bc.expected);
            },
            .tag_check => |tc| {
                const value = env.get(tc.var_id) orelse return true;
                return !tc.is or value != .null_val;
            },
            .var_compare => |vc| {
                // `a == n`, `b < n` and the values of `a` and `b` can exclude each other, so the range
                // of `n` comes from its other relations too.
                const possible = self.rangeFromRelations(vc.var1_id, env, .all).orders(self.rangeFromRelations(vc.var2_id, env, .all));
                var order = possible.both(.of(vc.op));
                if (self.excludesValueOf(vc.var1_id, vc.var2_id, env) or self.excludesValueOf(vc.var2_id, vc.var1_id, env)) order.equal = false;
                return !order.isImpossible();
            },
            .literal_bool => |lb| return lb.value,
        }
    }

    pub fn size(self: *const ConstraintManager) usize {
        return self.constraints.items.len;
    }

    pub fn eql(self: *const ConstraintManager, other: *const ConstraintManager) bool {
        if (self.has_contradiction != other.has_contradiction) return false;
        if (self.constraints.items.len != other.constraints.items.len) return false;
        for (self.constraints.items, other.constraints.items) |constraint, at_same_place| {
            if (!constraint.eql(at_same_place) and !other.has(constraint)) return false;
        }
        return true;
    }

    pub fn computeHash(self: *const ConstraintManager) u64 {
        var combined_hash: u64 = 0;
        for (self.constraints.items) |c| {
            combined_hash ^= c.hash();
        }
        return combined_hash;
    }

    /// True when every constraint of `self` holds wherever the constraints of `other` hold, so
    /// `self` is at least as general.
    pub fn subsumes(self: *const ConstraintManager, other: *const ConstraintManager) bool {
        for (self.constraints.items, 0..) |constraint, i| {
            const is_at_same_place = i < other.constraints.items.len and constraint.eql(other.constraints.items[i]);
            if (!is_at_same_place and !other.implies(constraint)) return false;
        }
        return true;
    }

    fn has(self: *const ConstraintManager, constraint: Constraint) bool {
        for (self.constraints.items) |existing| {
            if (existing.eql(constraint)) return true;
        }
        return false;
    }

    fn implies(self: *const ConstraintManager, constraint: Constraint) bool {
        switch (constraint) {
            .int_compare => |ic| {
                const range = self.rangeOf(ic.var_id);
                return switch (ic.op) {
                    .eq => Range.single(ic.value).holds(range),
                    .ne => !range.contains(ic.value) or self.excludes(ic.var_id, ic.value),
                    .ge => (Range{ .min = ic.value }).holds(range),
                    .le => (Range{ .max = ic.value }).holds(range),
                    .gt, .lt => unreachable, // stored as `ge` and `le`
                };
            },
            .null_check => |nc| {
                for (self.constraints.items) |known| {
                    if (!known.mentions(nc.var_id)) continue;
                    if (nc.is_null) {
                        if (known.eql(constraint)) return true;
                    } else if (known.impliesNonNull()) {
                        return nc.weak or known != .null_check or !known.null_check.weak;
                    }
                }
                return false;
            },
            .tag_check => |tc| {
                for (self.constraints.items) |known| {
                    if (known != .tag_check or known.tag_check.var_id != tc.var_id) continue;
                    const check = known.tag_check;
                    if (check.tag == tc.tag) return check.is == tc.is;
                    if (!tc.is and check.is and check.is_field and tc.is_field) return true;
                }
                return false;
            },
            .var_compare => |vc| {
                const known = self.relation(vc.var1_id, vc.var2_id) orelse return false;
                return Order.of(known).both(.of(vc.op)) == Order.of(known);
            },
            .bool_check, .literal_bool => return self.has(constraint),
        }
    }

    /// The constraints that hold on both of two paths. A widening point uses it as well: the
    /// limits come from the source, so they cannot grow without end.
    pub fn widen(self: *const ConstraintManager, other: *const ConstraintManager, allocator: std.mem.Allocator) !ConstraintManager {
        var result = ConstraintManager.init(allocator);
        errdefer result.deinit();

        for ([_][2]*const ConstraintManager{ .{ self, other }, .{ other, self } }) |pair| {
            for (pair[0].constraints.items) |constraint| {
                const is_common = switch (constraint) {
                    .var_compare => |vc| pair[1].relation(vc.var1_id, vc.var2_id) == vc.op,
                    else => pair[1].implies(constraint),
                };
                if (is_common) {
                    try result.addConstraint(constraint);
                    continue;
                }
                switch (constraint) {
                    .int_compare => |ic| {
                        const common = pair[0].rangeOf(ic.var_id).hull(pair[1].rangeOf(ic.var_id));
                        if (common.min) |min| try result.addConstraint(Constraint.intCompare(ic.var_id, .ge, min));
                        if (common.max) |max| try result.addConstraint(Constraint.intCompare(ic.var_id, .le, max));
                    },
                    // `<` on one path and `<=` on the other make `<=`, but no check of the source
                    // allows the equal value. A checker takes `<=` for such a check.
                    .var_compare => {},
                    .null_check, .bool_check, .tag_check, .literal_bool => {},
                }
                // Two different values that are not null still have that in common.
                if (constraint.impliesNonNull()) {
                    const var_id = constraint.variables()[0] orelse unreachable;
                    for ([_]Constraint{ Constraint.nullCheck(var_id, false), Constraint.guard(var_id) }) |check| {
                        if (!pair[0].implies(check) or !pair[1].implies(check)) continue;
                        try result.addConstraint(check);
                        break;
                    }
                }
            }
        }
        return result;
    }

    /// Refine an abstract value based on a constraint.
    /// Returns the refined value, or null if the constraint is unsatisfiable.
    pub fn refineValue(value: AbstractValue, constraint: Constraint) ?AbstractValue {
        switch (constraint) {
            .int_compare => |ic| {
                return refineValueWithIntConstraint(value, ic.op, ic.value);
            },
            .null_check => |nc| {
                if (nc.weak) return value;
                if (nc.is_null) {
                    // Constraint: variable is null
                    return switch (value) {
                        .null_val => .null_val,
                        .non_null => null, // Contradiction
                        .unknown => .null_val,
                        else => null, // Concrete int, range, or bool can't be null
                    };
                } else {
                    // Constraint: variable is non-null
                    return switch (value) {
                        .null_val => null, // Contradiction
                        .non_null => .non_null,
                        .unknown => .non_null,
                        .int_range, .concrete_int, .concrete_bool => value, // Ints and bools are non-null
                    };
                }
            },
            .bool_check => |bc| {
                return refineValueWithBoolCheck(value, bc.expected);
            },
            // The range of the other variable limits this one where a checker asks for it.
            .var_compare => return value,
            .tag_check => |tc| return if (tc.is and value == .null_val) null else value,
            .literal_bool => |lb| {
                // Literal bool constraints don't refine variable values;
                // they only affect path satisfiability
                return if (lb.value) value else null;
            },
        }
    }
};

fn isValueCompatibleWithIntConstraint(val: AbstractValue, op: CompareOp, value: i64) bool {
    switch (val) {
        .concrete_int => |v| {
            return switch (op) {
                .eq => v == value,
                .ne => v != value,
                .lt => v < value,
                .le => v <= value,
                .gt => v > value,
                .ge => v >= value,
            };
        },
        .int_range => |r| {
            return switch (op) {
                .eq => r.contains(value),
                .ne => !(r.min == value and r.max == value), // Only contradictory if range is single value equal to value
                .lt => r.min < value, // At least some values can be < value
                .le => r.min <= value,
                .gt => r.max > value,
                .ge => r.max >= value,
            };
        },
        else => return true, // Unknown, null, non_null are conservatively compatible
    }
}

fn isValueCompatibleWithNullCheck(val: AbstractValue, is_null: bool) bool {
    if (is_null) {
        // Checking if variable is null
        return switch (val) {
            .null_val => true,
            .non_null => false,
            .concrete_int, .int_range, .concrete_bool => false, // Ints and bools are not null
            .unknown => true,
        };
    } else {
        // Checking if variable is non-null
        return switch (val) {
            .null_val => false,
            .non_null => true,
            .concrete_int, .int_range, .concrete_bool => true,
            .unknown => true,
        };
    }
}

fn isValueCompatibleWithBoolCheck(val: AbstractValue, expected: bool) bool {
    return switch (val) {
        .concrete_bool => |b| b == expected,
        .unknown, .non_null => true,
        else => false, // Ints, ranges and null are not boolean values
    };
}

fn refineValueWithBoolCheck(value: AbstractValue, expected: bool) ?AbstractValue {
    return switch (value) {
        .unknown, .non_null => .{ .concrete_bool = expected },
        .concrete_bool => |b| if (b == expected) value else null, // Contradiction if different
        else => null, // Can't refine int/null to boolean - contradiction
    };
}

fn refineValueWithIntConstraint(value: AbstractValue, op: CompareOp, constraint_val: i64) ?AbstractValue {
    switch (value) {
        // A limit is not a value that the variable had, so it stays a constraint.
        .unknown, .non_null => return if (op == .eq) .{ .concrete_int = constraint_val } else value,
        .concrete_int => |v| {
            const satisfies = switch (op) {
                .eq => v == constraint_val,
                .ne => v != constraint_val,
                .lt => v < constraint_val,
                .le => v <= constraint_val,
                .gt => v > constraint_val,
                .ge => v >= constraint_val,
            };
            return if (satisfies) value else null;
        },
        .int_range => |r| {
            const new_range = switch (op) {
                .eq => if (r.contains(constraint_val)) AbstractValue.IntRange.single(constraint_val) else return null,
                .ne => r, // Can't easily narrow a range for !=
                .lt => blk: {
                    // x < minInt is unsatisfiable
                    if (constraint_val == std.math.minInt(i64)) return null;
                    if (r.min >= constraint_val) return null;
                    break :blk AbstractValue.IntRange.init(r.min, @min(r.max, constraint_val - 1));
                },
                .le => blk: {
                    if (r.min > constraint_val) return null;
                    break :blk AbstractValue.IntRange.init(r.min, @min(r.max, constraint_val));
                },
                .gt => blk: {
                    // x > maxInt is unsatisfiable
                    if (constraint_val == std.math.maxInt(i64)) return null;
                    if (r.max <= constraint_val) return null;
                    break :blk AbstractValue.IntRange.init(@max(r.min, constraint_val + 1), r.max);
                },
                .ge => blk: {
                    if (r.max < constraint_val) return null;
                    break :blk AbstractValue.IntRange.init(@max(r.min, constraint_val), r.max);
                },
            };
            return .{ .int_range = new_range };
        },
        .null_val, .concrete_bool => return value,
    }
}

test "a weak null check guards, and contradicts nothing" {
    const testing = std.testing;
    var env = Environment.init(testing.allocator);
    defer env.deinit();
    var cm = ConstraintManager.init(testing.allocator);
    defer cm.deinit();
    const list = ids.varId(1);
    const element_set: Constraint = .{ .null_check = .{ .var_id = list, .is_null = false, .weak = true } };
    try env.set(list, .null_val);

    try cm.addConstraint(element_set);
    try cm.addConstraint(element_set);
    try testing.expectEqual(@as(usize, 1), cm.size());
    try testing.expect(cm.isSatisfiable(&env));

    // Another element is null.
    try cm.addConstraint(element_set.negate());
    try testing.expectEqual(@as(usize, 1), cm.size());
    try testing.expect(cm.isSatisfiable(&env));
}

test "weakenConstraintsOn keeps one guard for a variable, and a later null check removes it" {
    const testing = std.testing;
    const changing = ids.varId(1);
    const other = ids.varId(2);
    var changed: ChangedVars = .empty;
    defer changed.deinit(testing.allocator);
    try changed.put(testing.allocator, changing, .possible);
    var env = Environment.init(testing.allocator);
    defer env.deinit();
    var cm = ConstraintManager.init(testing.allocator);
    defer cm.deinit();

    for (0..3) |_| {
        try cm.addConstraint(Constraint.nullCheck(changing, false));
        try cm.addConstraint(Constraint.boolCheck(other, true));
        cm.weakenConstraintsOn(&changed);
    }
    try testing.expectEqual(@as(usize, 2), cm.size());
    try cm.addConstraint(Constraint.nullCheck(changing, true));
    try testing.expectEqual(@as(usize, 2), cm.size());
    try testing.expect(cm.isSatisfiable(&env));
    try cm.addConstraint(Constraint.boolCheck(other, false));
    try testing.expect(!cm.isSatisfiable(&env));
}

test "a full set takes no new constraint" {
    const testing = std.testing;
    var env = Environment.init(testing.allocator);
    defer env.deinit();
    var cm = ConstraintManager.init(testing.allocator);
    defer cm.deinit();

    for (0..max_constraints + 1) |i| try cm.addConstraint(Constraint.nullCheck(ids.varId(@intCast(i)), false));
    try testing.expectEqual(max_constraints, cm.size());
    try cm.addConstraint(Constraint.nullCheck(ids.varId(max_constraints), true));
    try testing.expect(cm.isSatisfiable(&env));

    // An assignment makes room.
    cm.removeConstraintsOn(ids.varId(0));
    try cm.addConstraint(Constraint.nullCheck(ids.varId(max_constraints), true));
    try testing.expectEqual(max_constraints, cm.size());
    try testing.expect(cm.isSatisfiable(&env));
}

test "guards for values leave room for checks" {
    const testing = std.testing;
    var env = Environment.init(testing.allocator);
    defer env.deinit();
    var cm = ConstraintManager.init(testing.allocator);
    defer cm.deinit();

    for (0..max_constraints) |i| try cm.addGuardForValue(ids.varId(@intCast(i)));
    const checked = ids.varId(max_constraints);
    try cm.addConstraint(Constraint.nullCheck(checked, false));
    try cm.addConstraint(Constraint.nullCheck(checked, true));
    try testing.expect(!cm.isSatisfiable(&env));
}

test "weakenConstraintsOn keeps the null check of a variable that is not known to change" {
    const testing = std.testing;
    const unclear = ids.varId(1);
    var changed: ChangedVars = .empty;
    defer changed.deinit(testing.allocator);
    try changed.put(testing.allocator, unclear, .unknown);
    var env = Environment.init(testing.allocator);
    defer env.deinit();
    var cm = ConstraintManager.init(testing.allocator);
    defer cm.deinit();

    try cm.addConstraint(Constraint.nullCheck(unclear, false));
    try cm.addConstraint(Constraint.boolCheck(unclear, true));
    cm.weakenConstraintsOn(&changed);
    try testing.expectEqual(@as(usize, 1), cm.size());
    try cm.addConstraint(Constraint.boolCheck(unclear, false));
    try testing.expect(cm.isSatisfiable(&env));
    try cm.addConstraint(Constraint.nullCheck(unclear, true));
    try testing.expect(!cm.isSatisfiable(&env));
}

test "a weak and a strong null check have the weak one in common" {
    const testing = std.testing;
    const list = ids.varId(1);
    const weak: Constraint = .{ .null_check = .{ .var_id = list, .is_null = false, .weak = true } };
    var checked = ConstraintManager.init(testing.allocator);
    defer checked.deinit();
    try checked.addConstraint(Constraint.nullCheck(list, false));
    var changed = ConstraintManager.init(testing.allocator);
    defer changed.deinit();
    try changed.addConstraint(weak);

    for ([_][2]*const ConstraintManager{ .{ &checked, &changed }, .{ &changed, &checked } }) |pair| {
        var common = try pair[0].widen(pair[1], testing.allocator);
        defer common.deinit();
        try testing.expectEqual(@as(usize, 1), common.size());
        try testing.expect(common.constraints.items[0].eql(weak));
    }
    try testing.expect(changed.subsumes(&checked));
    try testing.expect(!checked.subsumes(&changed));
}

test "Constraint creation and equality" {
    const testing = std.testing;

    const c1 = Constraint.intCompare(ids.varId(1), .eq, 42);
    const c2 = Constraint.intCompare(ids.varId(1), .eq, 42);
    const c3 = Constraint.intCompare(ids.varId(1), .ne, 42);

    try testing.expect(c1.eql(c2));
    try testing.expect(!c1.eql(c3));
}

test "Constraint negation" {
    const testing = std.testing;

    const c1 = Constraint.intCompare(ids.varId(1), .eq, 42);
    const neg = c1.negate();
    try testing.expect(neg.eql(Constraint.intCompare(ids.varId(1), .ne, 42)));

    const c2 = Constraint.nullCheck(ids.varId(2), true);
    const neg2 = c2.negate();
    try testing.expect(neg2.eql(Constraint.nullCheck(ids.varId(2), false)));
}

test "ConstraintManager basic operations" {
    const testing = std.testing;
    const allocator = testing.allocator;

    var cm = ConstraintManager.init(allocator);
    defer cm.deinit();

    try testing.expectEqual(@as(usize, 0), cm.size());

    try cm.addConstraint(Constraint.intCompare(ids.varId(1), .eq, 42));
    try cm.addConstraint(Constraint.nullCheck(ids.varId(2), true));

    try testing.expectEqual(@as(usize, 2), cm.size());
}

test "ConstraintManager cloning" {
    const testing = std.testing;
    const allocator = testing.allocator;

    var cm = ConstraintManager.init(allocator);
    defer cm.deinit();

    try cm.addConstraint(Constraint.intCompare(ids.varId(1), .eq, 42));
    try cm.addConstraint(Constraint.nullCheck(ids.varId(2), true));

    var cm2 = try cm.clone();
    defer cm2.deinit();

    try testing.expect(cm.eql(&cm2));
}

test "ConstraintManager clone is independent of the source" {
    const testing = std.testing;
    const allocator = testing.allocator;

    var cm = ConstraintManager.init(allocator);
    defer cm.deinit();
    try cm.addConstraint(Constraint.intCompare(ids.varId(1), .eq, 42));
    try cm.addConstraint(Constraint.nullCheck(ids.varId(2), true));
    try cm.addConstraint(Constraint.boolCheck(ids.varId(3), true));

    var copy = try cm.clone();
    defer copy.deinit();
    try testing.expect(!copy.has_contradiction);

    try copy.addConstraint(Constraint.intCompare(ids.varId(1), .eq, 43));
    try testing.expect(copy.has_contradiction);
    try testing.expect(!cm.has_contradiction);
    try testing.expectEqual(@as(usize, 3), cm.constraints.items.len);

    try cm.addConstraint(Constraint.nullCheck(ids.varId(2), false));
    try testing.expect(cm.has_contradiction);

    var contradictory = try cm.clone();
    defer contradictory.deinit();
    try testing.expect(contradictory.has_contradiction);
    try testing.expect(cm.eql(&contradictory));
}

test "ConstraintManager satisfiability with environment" {
    const testing = std.testing;
    const allocator = testing.allocator;

    var env = Environment.init(allocator);
    defer env.deinit();

    try env.set(ids.varId(1), .{ .concrete_int = 42 });

    var cm = ConstraintManager.init(allocator);
    defer cm.deinit();

    try cm.addConstraint(Constraint.intCompare(ids.varId(1), .eq, 42));

    try testing.expect(cm.isSatisfiable(&env));

    try cm.addConstraint(Constraint.intCompare(ids.varId(1), .eq, 43));
    try testing.expect(!cm.isSatisfiable(&env));
}

test "ConstraintManager null check satisfiability" {
    const testing = std.testing;
    const allocator = testing.allocator;

    var env = Environment.init(allocator);
    defer env.deinit();

    try env.set(ids.varId(1), .null_val);

    var cm = ConstraintManager.init(allocator);
    defer cm.deinit();

    try cm.addConstraint(Constraint.nullCheck(ids.varId(1), true));
    try testing.expect(cm.isSatisfiable(&env));

    try cm.addConstraint(Constraint.nullCheck(ids.varId(1), false));
    try testing.expect(!cm.isSatisfiable(&env));
}

test "ConstraintManager contradictory constraints" {
    const testing = std.testing;
    const allocator = testing.allocator;

    var env = Environment.init(allocator);
    defer env.deinit();

    try env.set(ids.varId(1), .{ .concrete_int = 42 });

    var cm = ConstraintManager.init(allocator);
    defer cm.deinit();

    try cm.addConstraint(Constraint.intCompare(ids.varId(1), .eq, 42));
    try cm.addConstraint(Constraint.intCompare(ids.varId(1), .ne, 42));

    try testing.expect(!cm.isSatisfiable(&env));
}

test "ConstraintManager removeConstraintsOn drops every constraint on the variable and no other" {
    const testing = std.testing;
    const allocator = testing.allocator;

    var cm = ConstraintManager.init(allocator);
    defer cm.deinit();

    var env = Environment.init(allocator);
    defer env.deinit();

    const assigned = ids.varId(1);
    const other = ids.varId(2);
    try cm.addConstraint(Constraint.nullCheck(assigned, false));
    try cm.addConstraint(Constraint.intCompare(assigned, .gt, 3));
    try cm.addConstraint(Constraint.boolCheck(assigned, true));
    try cm.addConstraint(Constraint.varCompare(assigned, .le, other));
    try cm.addConstraint(Constraint.varCompare(other, .le, assigned));
    try cm.addConstraint(Constraint.nullCheck(other, false));

    cm.removeConstraintsOn(assigned);

    try testing.expectEqual(@as(usize, 1), cm.size());
    try testing.expect(cm.constraints.items[0].eql(Constraint.nullCheck(other, false)));

    // The opposite of a removed constraint does not contradict anything, the opposite of a kept one does.
    try cm.addConstraint(Constraint.intCompare(assigned, .lt, 0));
    try cm.addConstraint(Constraint.varCompare(assigned, .gt, other));
    try testing.expect(cm.isSatisfiable(&env));
    try cm.addConstraint(Constraint.nullCheck(other, true));
    try testing.expect(!cm.isSatisfiable(&env));
}

test "ConstraintManager refineValue for int constraint" {
    const testing = std.testing;

    const refined = ConstraintManager.refineValue(.unknown, Constraint.intCompare(ids.varId(1), .eq, 42));
    try testing.expect(refined != null);
    try testing.expect(refined.?.eql(.{ .concrete_int = 42 }));
}

test "ConstraintManager refineValue for null constraint" {
    const testing = std.testing;

    const refined = ConstraintManager.refineValue(.unknown, Constraint.nullCheck(ids.varId(1), true));
    try testing.expect(refined != null);
    try testing.expect(refined.?.eql(.null_val));
}

test "isValueCompatibleWithIntConstraint" {
    const testing = std.testing;

    const val: AbstractValue = .{ .concrete_int = 10 };
    try testing.expect(isValueCompatibleWithIntConstraint(val, .eq, 10));
    try testing.expect(!isValueCompatibleWithIntConstraint(val, .eq, 11));
}

test "isValueCompatibleWithNullCheck" {
    const testing = std.testing;

    const null_val: AbstractValue = .null_val;
    try testing.expect(isValueCompatibleWithNullCheck(null_val, true));
    try testing.expect(!isValueCompatibleWithNullCheck(null_val, false));
}

test "ConstraintManager widen keeps intersection" {
    const testing = std.testing;
    const allocator = testing.allocator;

    var cm1 = ConstraintManager.init(allocator);
    defer cm1.deinit();

    var cm2 = ConstraintManager.init(allocator);
    defer cm2.deinit();

    // Shared constraint
    const shared = Constraint.intCompare(ids.varId(1), .eq, 42);
    try cm1.addConstraint(shared);
    try cm2.addConstraint(shared);

    // Constraint only in cm1
    try cm1.addConstraint(Constraint.intCompare(ids.varId(2), .lt, 10));

    // Constraint only in cm2
    try cm2.addConstraint(Constraint.nullCheck(ids.varId(3), true));

    var widened = try cm1.widen(&cm2, testing.allocator);
    defer widened.deinit();

    // Only the shared constraint should remain
    try testing.expectEqual(@as(usize, 1), widened.size());

    // Verify the shared constraint is present
    var found = false;
    for (widened.constraints.items) |c| {
        if (c.eql(shared)) {
            found = true;
            break;
        }
    }
    try testing.expect(found);
}

test "ConstraintManager widen with empty managers" {
    const testing = std.testing;
    const allocator = testing.allocator;

    var cm1 = ConstraintManager.init(allocator);
    defer cm1.deinit();

    var cm2 = ConstraintManager.init(allocator);
    defer cm2.deinit();

    // Both empty
    var widened1 = try cm1.widen(&cm2, testing.allocator);
    defer widened1.deinit();
    try testing.expectEqual(@as(usize, 0), widened1.size());

    // One has constraints, one empty -> result empty (intersection)
    try cm1.addConstraint(Constraint.intCompare(ids.varId(1), .eq, 42));

    var widened2 = try cm1.widen(&cm2, testing.allocator);
    defer widened2.deinit();
    try testing.expectEqual(@as(usize, 0), widened2.size());
}

test "ConstraintManager widen with identical constraints" {
    const testing = std.testing;
    const allocator = testing.allocator;

    var cm1 = ConstraintManager.init(allocator);
    defer cm1.deinit();

    var cm2 = ConstraintManager.init(allocator);
    defer cm2.deinit();

    try cm1.addConstraint(Constraint.intCompare(ids.varId(1), .eq, 42));
    try cm1.addConstraint(Constraint.nullCheck(ids.varId(2), false));

    try cm2.addConstraint(Constraint.intCompare(ids.varId(1), .eq, 42));
    try cm2.addConstraint(Constraint.nullCheck(ids.varId(2), false));

    var widened = try cm1.widen(&cm2, testing.allocator);
    defer widened.deinit();

    // All constraints should remain
    try testing.expectEqual(@as(usize, 2), widened.size());
}

test "bool_check constraint creation and equality" {
    const testing = std.testing;

    const c1 = Constraint.boolCheck(ids.varId(1), true);
    const c2 = Constraint.boolCheck(ids.varId(1), true);
    const c3 = Constraint.boolCheck(ids.varId(1), false);

    try testing.expect(c1.eql(c2));
    try testing.expect(!c1.eql(c3));
}

test "bool_check constraint negation" {
    const testing = std.testing;

    const c1 = Constraint.boolCheck(ids.varId(1), true);
    const neg = c1.negate();
    try testing.expect(neg.eql(Constraint.boolCheck(ids.varId(1), false)));

    const c2 = Constraint.boolCheck(ids.varId(2), false);
    const neg2 = c2.negate();
    try testing.expect(neg2.eql(Constraint.boolCheck(ids.varId(2), true)));
}

test "bool_check satisfiability with environment" {
    const testing = std.testing;
    const allocator = testing.allocator;

    var env = Environment.init(allocator);
    defer env.deinit();

    try env.set(ids.varId(1), .{ .concrete_bool = true });

    var cm = ConstraintManager.init(allocator);
    defer cm.deinit();

    try cm.addConstraint(Constraint.boolCheck(ids.varId(1), true));
    try testing.expect(cm.isSatisfiable(&env));

    try cm.addConstraint(Constraint.boolCheck(ids.varId(1), false));
    try testing.expect(!cm.isSatisfiable(&env));
}

test "bool_check contradictory constraints" {
    const testing = std.testing;
    const allocator = testing.allocator;

    var env = Environment.init(allocator);
    defer env.deinit();

    var cm = ConstraintManager.init(allocator);
    defer cm.deinit();

    try cm.addConstraint(Constraint.boolCheck(ids.varId(1), true));
    try cm.addConstraint(Constraint.boolCheck(ids.varId(1), false));

    try testing.expect(!cm.isSatisfiable(&env));
}

test "refineValue for bool_check constraint" {
    const testing = std.testing;

    // Refine unknown to concrete bool
    const refined_true = ConstraintManager.refineValue(.unknown, Constraint.boolCheck(ids.varId(1), true));
    try testing.expect(refined_true != null);
    try testing.expect(refined_true.?.eql(.{ .concrete_bool = true }));

    const refined_false = ConstraintManager.refineValue(.unknown, Constraint.boolCheck(ids.varId(1), false));
    try testing.expect(refined_false != null);
    try testing.expect(refined_false.?.eql(.{ .concrete_bool = false }));

    // Compatible bool value returns unchanged
    const same = ConstraintManager.refineValue(.{ .concrete_bool = true }, Constraint.boolCheck(ids.varId(1), true));
    try testing.expect(same != null);
    try testing.expect(same.?.eql(.{ .concrete_bool = true }));

    // Incompatible bool value returns null (contradiction)
    const contradiction = ConstraintManager.refineValue(.{ .concrete_bool = true }, Constraint.boolCheck(ids.varId(1), false));
    try testing.expect(contradiction == null);

    // Non-bool value with bool constraint returns null (contradiction)
    const int_with_bool = ConstraintManager.refineValue(.{ .concrete_int = 42 }, Constraint.boolCheck(ids.varId(1), true));
    try testing.expect(int_with_bool == null);
}

test "isValueCompatibleWithBoolCheck" {
    const testing = std.testing;

    const bool_true: AbstractValue = .{ .concrete_bool = true };
    const bool_false: AbstractValue = .{ .concrete_bool = false };

    try testing.expect(isValueCompatibleWithBoolCheck(bool_true, true));
    try testing.expect(!isValueCompatibleWithBoolCheck(bool_true, false));
    try testing.expect(isValueCompatibleWithBoolCheck(bool_false, false));
    try testing.expect(!isValueCompatibleWithBoolCheck(bool_false, true));

    // Unknown is conservatively compatible
    try testing.expect(isValueCompatibleWithBoolCheck(.unknown, true));
    try testing.expect(isValueCompatibleWithBoolCheck(.unknown, false));

    // `x = load() orelse return;` leaves a bool that is only known not to be null
    try testing.expect(isValueCompatibleWithBoolCheck(.non_null, true));
    try testing.expect(isValueCompatibleWithBoolCheck(.non_null, false));

    // Ints are not compatible with bool checks
    try testing.expect(!isValueCompatibleWithBoolCheck(.{ .concrete_int = 1 }, true));
}

test "ConstraintManager subsumes ordering" {
    const testing = std.testing;
    const allocator = testing.allocator;

    var general = ConstraintManager.init(allocator);
    defer general.deinit();

    var specific = ConstraintManager.init(allocator);
    defer specific.deinit();

    try specific.addConstraint(.{ .null_check = .{ .var_id = ids.varId(1), .is_null = false } });

    try testing.expect(general.subsumes(&specific));
    try testing.expect(!specific.subsumes(&general));
}

test "literal_bool constraint creation and equality" {
    const testing = std.testing;

    const c_true = Constraint.literalBool(true);
    const c_true2 = Constraint.literalBool(true);
    const c_false = Constraint.literalBool(false);

    try testing.expect(c_true.eql(c_true2));
    try testing.expect(!c_true.eql(c_false));
}

test "literal_bool constraint negation" {
    const testing = std.testing;

    const c_true = Constraint.literalBool(true);
    const neg = c_true.negate();
    try testing.expect(neg.eql(Constraint.literalBool(false)));

    const c_false = Constraint.literalBool(false);
    const neg2 = c_false.negate();
    try testing.expect(neg2.eql(Constraint.literalBool(true)));
}

test "literal_bool satisfiability - true is always satisfiable" {
    const testing = std.testing;
    const allocator = testing.allocator;

    var env = Environment.init(allocator);
    defer env.deinit();

    var cm = ConstraintManager.init(allocator);
    defer cm.deinit();

    // literal_bool(true) should always be satisfiable
    try cm.addConstraint(Constraint.literalBool(true));
    try testing.expect(cm.isSatisfiable(&env));
}

test "literal_bool satisfiability - false is never satisfiable" {
    const testing = std.testing;
    const allocator = testing.allocator;

    var env = Environment.init(allocator);
    defer env.deinit();

    var cm = ConstraintManager.init(allocator);
    defer cm.deinit();

    // literal_bool(false) should never be satisfiable (it's a contradiction)
    try cm.addConstraint(Constraint.literalBool(false));
    try testing.expect(!cm.isSatisfiable(&env));
}

test "literal_bool causes contradiction when false" {
    const testing = std.testing;
    const allocator = testing.allocator;

    var cm = ConstraintManager.init(allocator);
    defer cm.deinit();

    // Adding literal_bool(false) should mark the constraint manager as contradictory
    try cm.addConstraint(Constraint.literalBool(false));
    try testing.expect(cm.has_contradiction);

    // literal_bool(true) should not cause contradiction
    var cm2 = ConstraintManager.init(allocator);
    defer cm2.deinit();

    try cm2.addConstraint(Constraint.literalBool(true));
    try testing.expect(!cm2.has_contradiction);
}

test "literal_bool refineValue behavior" {
    const testing = std.testing;

    // literal_bool(true) doesn't change the value
    const unchanged = ConstraintManager.refineValue(.unknown, Constraint.literalBool(true));
    try testing.expect(unchanged != null);
    try testing.expect(unchanged.?.eql(.unknown));

    // literal_bool(false) returns null (unsatisfiable path)
    const pruned = ConstraintManager.refineValue(.unknown, Constraint.literalBool(false));
    try testing.expect(pruned == null);

    // Also works with concrete values
    const concrete_unchanged = ConstraintManager.refineValue(.{ .concrete_int = 42 }, Constraint.literalBool(true));
    try testing.expect(concrete_unchanged != null);
    try testing.expect(concrete_unchanged.?.eql(.{ .concrete_int = 42 }));

    const concrete_pruned = ConstraintManager.refineValue(.{ .concrete_int = 42 }, Constraint.literalBool(false));
    try testing.expect(concrete_pruned == null);
}

const TestSet = struct {
    manager: ConstraintManager,
    env: Environment,

    const x = ids.varId(1);
    const y = ids.varId(2);

    fn init(constraints: []const Constraint) !TestSet {
        var self: TestSet = .{ .manager = .init(std.testing.allocator), .env = .init(std.testing.allocator) };
        errdefer self.deinit();
        for (constraints) |constraint| try self.manager.addConstraint(constraint);
        return self;
    }

    fn deinit(self: *TestSet) void {
        self.manager.deinit();
        self.env.deinit();
    }

    fn expectSet(manager: *const ConstraintManager, expected: []const Constraint) !void {
        errdefer std.debug.print("constraints: {any}\n", .{manager.constraints.items});
        try std.testing.expectEqual(expected.len, manager.size());
        for (expected) |constraint| {
            for (manager.constraints.items) |existing| {
                if (existing.eql(constraint)) break;
            } else return error.TestExpectedEqual;
        }
    }
};

fn xIs(op: CompareOp, value: i64) Constraint {
    return Constraint.intCompare(TestSet.x, op, value);
}

fn xIsY(op: CompareOp) Constraint {
    return Constraint.varCompare(TestSet.x, op, TestSet.y);
}

fn tagIs(name: []const u8, is: bool, is_field: bool) Constraint {
    return .{ .tag_check = .{ .var_id = TestSet.x, .tag = Constraint.tagId(name), .is = is, .is_field = is_field } };
}

test "the same limits give the same set, in any order and form" {
    const cases = [_]struct { []const Constraint, []const Constraint }{
        .{ &.{ xIs(.gt, 3), xIs(.lt, 9), xIs(.ge, 2), xIs(.le, 20) }, &.{ xIs(.ge, 4), xIs(.le, 8) } },
        .{ &.{ xIs(.le, 8), xIs(.ge, 4), xIs(.gt, 3) }, &.{ xIs(.ge, 4), xIs(.le, 8) } },
        .{ &.{ xIs(.ge, 5), xIs(.le, 5) }, &.{xIs(.eq, 5)} },
        .{ &.{ xIs(.ge, 0), xIs(.ne, 0) }, &.{xIs(.ge, 1)} },
        .{ &.{ xIs(.ne, 1), xIs(.ne, 0), xIs(.ge, 0) }, &.{xIs(.ge, 2)} },
        .{ &.{ xIs(.ne, 9), xIs(.ge, 4), xIs(.le, 9) }, &.{ xIs(.ge, 4), xIs(.le, 8) } },
        .{ &.{ xIs(.ne, 6), xIs(.ne, 30), xIs(.ne, 6), xIs(.le, 9) }, &.{ xIs(.ne, 6), xIs(.le, 9) } },
        .{ &.{ xIs(.ne, 6), xIs(.eq, 7) }, &.{xIs(.eq, 7)} },
        .{ &.{ xIs(.eq, 7), xIs(.ne, 6), xIs(.ge, 1) }, &.{xIs(.eq, 7)} },
        .{ &.{ xIsY(.le), xIsY(.ne) }, &.{xIsY(.lt)} },
        .{ &.{ xIsY(.le), xIsY(.ge) }, &.{xIsY(.eq)} },
        .{ &.{Constraint.varCompare(TestSet.y, .lt, TestSet.x)}, &.{xIsY(.gt)} },
        .{ &.{ Constraint.nullCheck(TestSet.x, false), xIs(.eq, 5) }, &.{xIs(.eq, 5)} },
        .{ &.{ xIs(.ge, 5), Constraint.nullCheck(TestSet.x, false) }, &.{xIs(.ge, 5)} },
        .{ &.{ xIs(.ne, 5), Constraint.nullCheck(TestSet.x, false) }, &.{ xIs(.ne, 5), Constraint.nullCheck(TestSet.x, false) } },
        .{ &.{ tagIs("a", false, true), tagIs("b", true, true) }, &.{tagIs("b", true, true)} },
        .{ &.{ tagIs("b", true, true), tagIs("a", false, true) }, &.{tagIs("b", true, true)} },
    };
    for (cases) |case| {
        var set = try TestSet.init(case[0]);
        defer set.deinit();
        try TestSet.expectSet(&set.manager, case[1]);
        try std.testing.expect(set.manager.isSatisfiable(&set.env));
    }
}

test "constraints that cannot hold together" {
    const cases = [_][]const Constraint{
        &.{ xIs(.lt, 4), xIs(.gt, 4) },
        &.{ xIs(.lt, 5), xIs(.gt, 4) },
        &.{ xIs(.ge, 4), xIs(.le, 5), xIs(.ne, 4), xIs(.ne, 5) },
        &.{ xIs(.ne, 4), xIs(.eq, 4) },
        &.{ xIs(.eq, 4), xIs(.eq, 5) },
        &.{ xIsY(.lt), xIsY(.ge) },
        &.{ xIsY(.lt), Constraint.varCompare(TestSet.y, .le, TestSet.x) },
        &.{ xIsY(.eq), xIs(.le, 3), Constraint.intCompare(TestSet.y, .ge, 4) },
        &.{ xIsY(.gt), xIs(.le, 3), Constraint.intCompare(TestSet.y, .ge, 3) },
        &.{ Constraint.nullCheck(TestSet.x, true), xIs(.eq, 5) },
        &.{ xIs(.eq, 5), Constraint.nullCheck(TestSet.x, true) },
        &.{ tagIs("a", true, true), tagIs("b", true, true) },
        &.{ tagIs("a", true, false), tagIs("a", false, false) },
        &.{ tagIs("a", true, true), Constraint.nullCheck(TestSet.x, true) },
        &.{Constraint.varCompare(TestSet.x, .lt, TestSet.x)},
    };
    for (cases) |constraints| {
        var set = try TestSet.init(constraints);
        defer set.deinit();
        std.testing.expect(!set.manager.isSatisfiable(&set.env)) catch |err| {
            std.debug.print("constraints: {any}\n", .{constraints});
            return err;
        };

        var without_last = try TestSet.init(constraints[0 .. constraints.len - 1]);
        defer without_last.deinit();
        if (constraints.len > 1 and constraints[constraints.len - 1] != .var_compare) {
            try std.testing.expect(without_last.manager.contradicts(constraints[constraints.len - 1], &without_last.env));
        }
    }
}

test "constraints that can hold together" {
    const max = std.math.maxInt(i64);
    const min = std.math.minInt(i64);
    const cases = [_][]const Constraint{
        // A `u64` can be larger than any limit that can be written down here.
        &.{ xIs(.gt, max), xIs(.ne, 0) },
        &.{ xIs(.ge, max), xIs(.ne, max) },
        &.{ xIs(.lt, min), xIs(.ne, 0) },
        &.{ xIs(.le, min), xIs(.ne, min) },
        // Two names can stand for one value unless both are fields.
        &.{ tagIs("default", true, false), tagIs("fast", true, true) },
        &.{ tagIs("a", false, true), tagIs("b", false, true) },
        &.{ Constraint.guard(TestSet.x), Constraint.nullCheck(TestSet.x, true) },
        &.{ xIsY(.le), xIs(.ge, 3), Constraint.intCompare(TestSet.y, .le, 3) },
        &.{Constraint.varCompare(TestSet.x, .le, TestSet.x)},
    };
    for (cases) |constraints| {
        var set = try TestSet.init(constraints);
        defer set.deinit();
        std.testing.expect(set.manager.isSatisfiable(&set.env)) catch |err| {
            std.debug.print("constraints: {any}\n", .{constraints});
            return err;
        };
    }
}

test "the known range of a variable" {
    var set = try TestSet.init(&.{ xIs(.ge, 2), xIsY(.lt) });
    defer set.deinit();
    try std.testing.expectEqual(Range{ .min = 2 }, set.manager.knownRange(TestSet.x, &set.env));
    try std.testing.expectEqual(Range{ .min = 3 }, set.manager.knownRange(TestSet.y, &set.env));

    try set.env.set(TestSet.y, .{ .concrete_int = 6 });
    try std.testing.expectEqual(Range{ .min = 2, .max = 5 }, set.manager.knownRange(TestSet.x, &set.env));

    try set.env.set(TestSet.y, .{ .concrete_int = 2 });
    try std.testing.expect(!set.manager.isSatisfiable(&set.env));

    set.manager.removeConstraintsOn(TestSet.y);
    try std.testing.expectEqual(Range{ .min = 2 }, set.manager.knownRange(TestSet.x, &set.env));
    try std.testing.expectEqual(@as(?CompareOp, null), set.manager.relation(TestSet.x, TestSet.y));
}

test "what two sets have in common" {
    const non_null = Constraint.nullCheck(TestSet.x, false);
    const cases = [_]struct { []const Constraint, []const Constraint, []const Constraint }{
        .{ &.{xIs(.eq, 1)}, &.{xIs(.eq, 5)}, &.{ xIs(.ge, 1), xIs(.le, 5) } },
        .{ &.{xIs(.ge, 1)}, &.{xIs(.eq, 5)}, &.{xIs(.ge, 1)} },
        .{ &.{xIs(.ge, 1)}, &.{xIs(.le, 5)}, &.{non_null} },
        .{ &.{xIs(.ne, 0)}, &.{xIs(.ge, 3)}, &.{xIs(.ne, 0)} },
        .{ &.{xIs(.ne, 0)}, &.{xIs(.ne, 1)}, &.{} },
        .{ &.{ xIs(.ge, 1), xIs(.ne, 4) }, &.{xIs(.ge, 2)}, &.{xIs(.ge, 1)} },
        .{ &.{xIsY(.lt)}, &.{xIsY(.eq)}, &.{} },
        .{ &.{xIsY(.lt)}, &.{xIsY(.le)}, &.{} },
        .{ &.{xIsY(.le)}, &.{xIsY(.le)}, &.{xIsY(.le)} },
        .{ &.{xIsY(.lt)}, &.{xIsY(.ge)}, &.{} },
        .{ &.{xIs(.eq, 1)}, &.{Constraint.guard(TestSet.x)}, &.{Constraint.guard(TestSet.x)} },
        .{ &.{non_null}, &.{Constraint.guard(TestSet.x)}, &.{Constraint.guard(TestSet.x)} },
        .{ &.{Constraint.boolCheck(TestSet.x, true)}, &.{Constraint.boolCheck(TestSet.x, false)}, &.{non_null} },
        .{ &.{tagIs("a", true, true)}, &.{tagIs("b", false, true)}, &.{tagIs("b", false, true)} },
        .{ &.{tagIs("a", true, true)}, &.{}, &.{} },
    };
    for (cases) |case| {
        var first = try TestSet.init(case[0]);
        defer first.deinit();
        var second = try TestSet.init(case[1]);
        defer second.deinit();
        for ([_][2]*const ConstraintManager{ .{ &first.manager, &second.manager }, .{ &second.manager, &first.manager } }) |pair| {
            var common = try pair[0].widen(pair[1], std.testing.allocator);
            defer common.deinit();
            try TestSet.expectSet(&common, case[2]);
            try std.testing.expect(common.subsumes(pair[0]));
            try std.testing.expect(common.subsumes(pair[1]));
        }
    }
}

test "weakenConstraintsOn keeps only that a variable was not null" {
    var changed: ChangedVars = .empty;
    defer changed.deinit(std.testing.allocator);
    try changed.put(std.testing.allocator, TestSet.x, .possible);

    var set = try TestSet.init(&.{ xIs(.ge, 1), xIs(.le, 5), xIsY(.lt), Constraint.boolCheck(TestSet.y, true) });
    defer set.deinit();
    set.manager.weakenConstraintsOn(&changed);
    try TestSet.expectSet(&set.manager, &.{ Constraint.guard(TestSet.x), Constraint.boolCheck(TestSet.y, true) });

    var null_set = try TestSet.init(&.{Constraint.nullCheck(TestSet.x, true)});
    defer null_set.deinit();
    null_set.manager.weakenConstraintsOn(&changed);
    try TestSet.expectSet(&null_set.manager, &.{});
}
