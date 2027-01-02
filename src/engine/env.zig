const std = @import("std");
const ids = @import("../ids.zig");
const AbstractValue = @import("value.zig").AbstractValue;
const Unnamed = @import("analysis/scopes.zig").Unnamed;
pub const VarId = ids.VarId;

/// Environment: mapping from variables to abstract values.
/// Represents the known values of variables at a program point.
pub const Environment = struct {
    /// Map from variable ID to abstract value
    bindings: std.AutoHashMap(VarId, AbstractValue),
    allocator: std.mem.Allocator,

    pub fn init(allocator: std.mem.Allocator) Environment {
        return .{
            .bindings = std.AutoHashMap(VarId, AbstractValue).init(allocator),
            .allocator = allocator,
        };
    }

    pub fn deinit(self: *Environment) void {
        self.bindings.deinit();
    }

    pub fn clone(self: *const Environment) std.mem.Allocator.Error!Environment {
        return .{
            .bindings = try self.bindings.clone(),
            .allocator = self.allocator,
        };
    }

    pub fn get(self: *const Environment, var_id: VarId) ?AbstractValue {
        return self.bindings.get(var_id);
    }

    pub fn set(self: *Environment, var_id: VarId, value: AbstractValue) !void {
        try self.bindings.put(var_id, value);
    }

    pub fn remove(self: *Environment, var_id: VarId) void {
        _ = self.bindings.remove(var_id);
    }

    pub fn mentionsAny(self: *const Environment, unnamed: Unnamed) bool {
        var var_ids = self.bindings.keyIterator();
        while (var_ids.next()) |var_id| if (unnamed.contains(var_id.*)) return true;
        return false;
    }

    pub fn removeAll(self: *Environment, unnamed: Unnamed) std.mem.Allocator.Error!void {
        var kept = Environment.init(self.allocator);
        errdefer kept.deinit();
        var iter = self.bindings.iterator();
        while (iter.next()) |entry| {
            if (!unnamed.contains(entry.key_ptr.*)) try kept.set(entry.key_ptr.*, entry.value_ptr.*);
        }
        self.deinit();
        self.* = kept;
    }

    pub fn size(self: *const Environment) usize {
        return self.bindings.count();
    }

    pub fn eql(self: *const Environment, other: *const Environment) bool {
        if (self.bindings.count() != other.bindings.count()) return false;

        var iter = self.bindings.iterator();
        while (iter.next()) |entry| {
            if (other.bindings.get(entry.key_ptr.*)) |other_val| {
                if (!entry.value_ptr.*.eql(other_val)) return false;
            } else {
                return false;
            }
        }
        return true;
    }

    pub fn computeHash(self: *const Environment) u64 {
        // Use XOR-based hashing which is order-independent and requires no allocation
        var combined_hash: u64 = 0;

        var iter = self.bindings.iterator();
        while (iter.next()) |entry| {
            combined_hash ^= std.hash.int(entry.value_ptr.*.hash() +% ids.varIndex(entry.key_ptr.*) *% @as(u64, 0x9e3779b97f4a7c15));
        }

        return combined_hash;
    }

    /// Widening operator for environments.
    /// Used at widening points to ensure convergence.
    /// - Union of variables from both environments.
    /// - For variables in both: widen the values.
    /// - For variables in only one side: set to `unknown`.
    pub fn widen(self: *const Environment, other: *const Environment, allocator: std.mem.Allocator) !Environment {
        var result = Environment.init(allocator);
        errdefer result.deinit();

        // Size the table once: growing it entry by entry rehashes it repeatedly.
        var only_in_other: u32 = 0;
        var other_keys = other.bindings.keyIterator();
        while (other_keys.next()) |var_id| {
            if (!self.bindings.contains(var_id.*)) only_in_other += 1;
        }
        try result.bindings.ensureTotalCapacity(self.bindings.count() + only_in_other);

        // Process variables from self
        var self_iter = self.bindings.iterator();
        while (self_iter.next()) |entry| {
            const var_id = entry.key_ptr.*;
            const self_val = entry.value_ptr.*;

            if (other.bindings.get(var_id)) |other_val| {
                // Variable exists in both: widen
                try result.bindings.put(var_id, self_val.widen(other_val));
            } else {
                // Variable only in self: widen to unknown
                try result.bindings.put(var_id, .unknown);
            }
        }

        // Process variables only in other (not in self)
        var other_iter = other.bindings.iterator();
        while (other_iter.next()) |entry| {
            const var_id = entry.key_ptr.*;
            if (!self.bindings.contains(var_id)) {
                // Variable only in other: set to unknown
                try result.bindings.put(var_id, .unknown);
            }
        }

        return result;
    }

    /// Returns true if `self` is at least as general as `other`.
    /// Missing bindings in `self` are treated as `unknown`.
    pub fn subsumes(self: *const Environment, other: *const Environment) bool {
        var iter = self.bindings.iterator();
        while (iter.next()) |entry| {
            const var_id = entry.key_ptr.*;
            const self_val = entry.value_ptr.*;
            const other_val = other.bindings.get(var_id) orelse .unknown;
            if (!self_val.subsumes(other_val)) return false;
        }
        return true;
    }
};

test "Environment operations" {
    const testing = std.testing;
    const allocator = testing.allocator;

    var env = Environment.init(allocator);
    defer env.deinit();

    try testing.expectEqual(@as(usize, 0), env.size());
    try testing.expect(env.get(ids.varId(1)) == null);

    try env.set(ids.varId(1), .{ .concrete_int = 42 });
    try testing.expectEqual(@as(usize, 1), env.size());

    const val = env.get(ids.varId(1));
    try testing.expect(val != null);
    try testing.expect(val.?.eql(.{ .concrete_int = 42 }));

    try env.set(ids.varId(2), .non_null);
    try testing.expectEqual(@as(usize, 2), env.size());

    env.remove(ids.varId(1));
    try testing.expectEqual(@as(usize, 1), env.size());
    try testing.expect(env.get(ids.varId(1)) == null);
}

test "Environment equality and cloning" {
    const testing = std.testing;
    const allocator = testing.allocator;

    var env1 = Environment.init(allocator);
    defer env1.deinit();

    try env1.set(ids.varId(1), .{ .concrete_int = 10 });
    try env1.set(ids.varId(2), .non_null);

    var env2 = try env1.clone();
    defer env2.deinit();

    try testing.expect(env1.eql(&env2));

    try env2.set(ids.varId(1), .{ .concrete_int = 20 });
    try testing.expect(!env1.eql(&env2));
}

test "Environment widen with overlapping variables" {
    const testing = std.testing;
    const allocator = testing.allocator;

    var env1 = Environment.init(allocator);
    defer env1.deinit();

    var env2 = Environment.init(allocator);
    defer env2.deinit();

    // Same variable, same value -> preserved
    try env1.set(ids.varId(1), .{ .concrete_int = 10 });
    try env2.set(ids.varId(1), .{ .concrete_int = 10 });

    // Same variable, different value -> widened
    try env1.set(ids.varId(2), .{ .concrete_int = 20 });
    try env2.set(ids.varId(2), .{ .concrete_int = 30 });

    var widened = try env1.widen(&env2, allocator);
    defer widened.deinit();

    // var1 should be preserved (same value)
    const val1 = widened.get(ids.varId(1));
    try testing.expect(val1 != null);
    try testing.expect(val1.?.eql(.{ .concrete_int = 10 }));

    // var2 should be widened to unknown (different concrete ints)
    const val2 = widened.get(ids.varId(2));
    try testing.expect(val2 != null);
    try testing.expect(val2.?.isUnknown());
}

test "Environment widen with disjoint variables" {
    const testing = std.testing;
    const allocator = testing.allocator;

    var env1 = Environment.init(allocator);
    defer env1.deinit();

    var env2 = Environment.init(allocator);
    defer env2.deinit();

    // Variable only in env1
    try env1.set(ids.varId(1), .{ .concrete_int = 10 });

    // Variable only in env2
    try env2.set(ids.varId(2), .{ .concrete_int = 20 });

    var widened = try env1.widen(&env2, allocator);
    defer widened.deinit();

    // Both variables should be present but widened to unknown
    try testing.expectEqual(@as(usize, 2), widened.size());

    const val1 = widened.get(ids.varId(1));
    try testing.expect(val1 != null);
    try testing.expect(val1.?.isUnknown());

    const val2 = widened.get(ids.varId(2));
    try testing.expect(val2 != null);
    try testing.expect(val2.?.isUnknown());
}

test "Environment widen with empty environments" {
    const testing = std.testing;
    const allocator = testing.allocator;

    var env1 = Environment.init(allocator);
    defer env1.deinit();

    var env2 = Environment.init(allocator);
    defer env2.deinit();

    // Both empty
    var widened1 = try env1.widen(&env2, allocator);
    defer widened1.deinit();
    try testing.expectEqual(@as(usize, 0), widened1.size());

    // One has values, one empty
    try env1.set(ids.varId(1), .{ .concrete_int = 10 });

    var widened2 = try env1.widen(&env2, allocator);
    defer widened2.deinit();

    try testing.expectEqual(@as(usize, 1), widened2.size());
    const val = widened2.get(ids.varId(1));
    try testing.expect(val != null);
    try testing.expect(val.?.isUnknown());
}

test "Environment subsumes respects missing bindings as unknown" {
    const testing = std.testing;
    const allocator = testing.allocator;

    var general = Environment.init(allocator);
    defer general.deinit();

    var specific = Environment.init(allocator);
    defer specific.deinit();

    try specific.set(ids.varId(1), .{ .concrete_int = 42 });

    try testing.expect(general.subsumes(&specific));
    try testing.expect(!specific.subsumes(&general));
}
