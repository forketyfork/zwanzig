const std = @import("std");
const ids = @import("../ids.zig");

const Unnamed = @import("analysis/scopes.zig").Unnamed;
const VarId = ids.VarId;

/// The token of the expression that stores a resource in a field, by the id of the field.
pub const PartTokens = std.AutoHashMap(VarId, u32);

pub const ResourceState = enum {
    unknown,
    allocated,
    freed,
    non_allocated,
    open,
    closed,
    /// Where paths meet, one of them has released the resource, and a deferred statement that always
    /// runs releases it later. On that path it is the second release.
    released_on_some_path,

    fn isReleased(self: ResourceState) bool {
        return switch (self) {
            .freed, .closed, .released_on_some_path => true,
            .unknown, .allocated, .non_allocated, .open => false,
        };
    }
};

pub const StoreViolationKind = enum {
    double_free,
    free_without_alloc,
    double_close,
    close_without_open,
    use_after_free,
    use_after_close,
    resource_leak,
    /// A resource with a queued deferred free was passed into a container
    /// declared in a scope that outlives the defer. When the defer fires
    /// at block exit the container is left holding a freed slice.
    defer_frees_escapee,
};

pub const StoreViolation = struct {
    region: VarId,
    kind: StoreViolationKind,
    call_token: ?u32,

    pub fn eql(self: StoreViolation, other: StoreViolation) bool {
        return self.region == other.region and self.kind == other.kind and self.call_token == other.call_token;
    }

    pub fn hash(self: StoreViolation) u64 {
        var hasher = std.hash.Wyhash.init(0);
        const region_index = ids.varIndex(self.region);
        hasher.update(std.mem.asBytes(&region_index));
        hasher.update(std.mem.asBytes(&self.kind));
        const has_token: u8 = if (self.call_token) |_| 1 else 0;
        hasher.update(std.mem.asBytes(&has_token));
        if (self.call_token) |token| {
            hasher.update(std.mem.asBytes(&token));
        }
        return hasher.final();
    }
};

/// What a `defer` does with a resource, and the block whose end runs it. An `errdefer` that releases
/// the resource in any way is `on_error`.
pub const PendingRelease = packed struct(u64) {
    scope_node: u32,
    action: enum(u31) { free, close, on_error },
    /// The release is not under a condition in the deferred code.
    is_certain: bool,
};

pub const Owner = struct {
    container: VarId,
    how: How,

    pub const How = enum {
        /// The container got the resource as a part of a literal or in a field.
        holds,
        /// The container is the result of a call that got the resource, and may have kept it.
        may_hold,
    };

    fn eql(self: Owner, other: Owner) bool {
        return self.container == other.container and self.how == other.how;
    }
};

pub const Store = struct {
    resources: std.AutoHashMap(VarId, ResourceState),
    violations: std.ArrayList(StoreViolation),
    aliases: std.AutoHashMap(VarId, VarId),
    /// The resources that a `defer` or an `errdefer` releases later. One with a `defer` still
    /// belongs to the function, and a container that outlives the block must not get it. The release
    /// itself happens where the graph runs the statement.
    pending_releases: std.AutoHashMap(VarId, PendingRelease),
    owners: std.AutoHashMap(VarId, Owner),
    allocator: std.mem.Allocator,

    pub fn init(allocator: std.mem.Allocator) Store {
        return .{
            .resources = std.AutoHashMap(VarId, ResourceState).init(allocator),
            .violations = .empty,
            .aliases = std.AutoHashMap(VarId, VarId).init(allocator),
            .pending_releases = std.AutoHashMap(VarId, PendingRelease).init(allocator),
            .owners = std.AutoHashMap(VarId, Owner).init(allocator),
            .allocator = allocator,
        };
    }

    pub fn deinit(self: *Store) void {
        self.resources.deinit();
        self.violations.deinit(self.allocator);
        self.aliases.deinit();
        self.pending_releases.deinit();
        self.owners.deinit();
    }

    pub fn clone(self: *const Store) std.mem.Allocator.Error!Store {
        const allocator = self.allocator;
        var resources = try cloneMap(&self.resources, allocator);
        errdefer resources.deinit();
        var violations = try self.violations.clone(allocator);
        errdefer violations.deinit(allocator);
        var aliases = try cloneMap(&self.aliases, allocator);
        errdefer aliases.deinit();
        var pending_releases = try cloneMap(&self.pending_releases, allocator);
        errdefer pending_releases.deinit();
        var owners = try cloneMap(&self.owners, allocator);
        errdefer owners.deinit();

        return .{
            .resources = resources,
            .violations = violations,
            .aliases = aliases,
            .pending_releases = pending_releases,
            .owners = owners,
            .allocator = allocator,
        };
    }

    /// Copies a map into `allocator` in one allocation at its final capacity, unlike a
    /// `put` per entry, which grows and rehashes the table repeatedly.
    fn cloneMap(map: anytype, allocator: std.mem.Allocator) !@TypeOf(map.*) {
        return .{
            .unmanaged = try map.unmanaged.clone(allocator),
            .allocator = allocator,
            .ctx = map.ctx,
        };
    }

    pub fn eql(self: *const Store, other: *const Store) bool {
        if (self.resources.count() != other.resources.count()) return false;
        var iter = self.resources.iterator();
        while (iter.next()) |entry| {
            if (other.resources.get(entry.key_ptr.*)) |other_state| {
                if (entry.value_ptr.* != other_state) return false;
            } else {
                return false;
            }
        }

        if (self.violations.items.len != other.violations.items.len) return false;
        for (self.violations.items) |lhs| {
            var found = false;
            for (other.violations.items) |rhs| {
                if (lhs.eql(rhs)) {
                    found = true;
                    break;
                }
            }
            if (!found) return false;
        }

        if (self.aliases.count() != other.aliases.count()) return false;
        var alias_iter = self.aliases.iterator();
        while (alias_iter.next()) |entry| {
            if (other.aliases.get(entry.key_ptr.*)) |other_target| {
                if (entry.value_ptr.* != other_target) return false;
            } else {
                return false;
            }
        }

        if (self.pending_releases.count() != other.pending_releases.count()) return false;
        var pending_iter = self.pending_releases.iterator();
        while (pending_iter.next()) |entry| {
            if (other.pending_releases.get(entry.key_ptr.*)) |other_entry| {
                if (entry.value_ptr.* != other_entry) return false;
            } else {
                return false;
            }
        }

        if (self.owners.count() != other.owners.count()) return false;
        var owners_iter = self.owners.iterator();
        while (owners_iter.next()) |entry| {
            if (other.owners.get(entry.key_ptr.*)) |other_owner| {
                if (!entry.value_ptr.eql(other_owner)) return false;
            } else {
                return false;
            }
        }

        return true;
    }

    pub fn computeHash(self: *const Store) u64 {
        var violations_hash: u64 = 0;
        for (self.violations.items) |violation| {
            violations_hash ^= violation.hash();
        }

        var resources_hash: u64 = 0;

        var iter = self.resources.iterator();
        while (iter.next()) |entry| {
            var hasher = std.hash.Wyhash.init(0);
            const key = ids.varIndex(entry.key_ptr.*);
            hasher.update(std.mem.asBytes(&key));
            hasher.update(std.mem.asBytes(&entry.value_ptr.*));
            resources_hash ^= hasher.final();
        }

        var aliases_hash: u64 = 0;
        var alias_iter = self.aliases.iterator();
        while (alias_iter.next()) |entry| {
            var hasher = std.hash.Wyhash.init(0);
            const key = ids.varIndex(entry.key_ptr.*);
            const value = ids.varIndex(entry.value_ptr.*);
            hasher.update(std.mem.asBytes(&key));
            hasher.update(std.mem.asBytes(&value));
            aliases_hash ^= hasher.final();
        }

        var pending_hash: u64 = 0;
        var pending_iter = self.pending_releases.iterator();
        while (pending_iter.next()) |entry| {
            var hasher = std.hash.Wyhash.init(0);
            const key = ids.varIndex(entry.key_ptr.*);
            hasher.update(std.mem.asBytes(&key));
            hasher.update(std.mem.asBytes(entry.value_ptr));
            pending_hash ^= hasher.final();
        }

        var owners_hash: u64 = 0;
        var owners_iter = self.owners.iterator();
        while (owners_iter.next()) |entry| {
            var hasher = std.hash.Wyhash.init(0);
            const key = ids.varIndex(entry.key_ptr.*);
            const value = ids.varIndex(entry.value_ptr.container);
            hasher.update(std.mem.asBytes(&key));
            hasher.update(std.mem.asBytes(&value));
            hasher.update(std.mem.asBytes(&entry.value_ptr.how));
            owners_hash ^= hasher.final();
        }

        var hasher = std.hash.Wyhash.init(0);
        const resources_count = self.resources.count();
        const violations_len = self.violations.items.len;
        hasher.update(std.mem.asBytes(&resources_hash));
        hasher.update(std.mem.asBytes(&violations_hash));
        hasher.update(std.mem.asBytes(&violations_len));
        hasher.update(std.mem.asBytes(&aliases_hash));
        hasher.update(std.mem.asBytes(&pending_hash));
        hasher.update(std.mem.asBytes(&owners_hash));
        hasher.update(std.mem.asBytes(&resources_count));
        const aliases_count = self.aliases.count();
        const pending_count = self.pending_releases.count();
        const owners_count = self.owners.count();
        hasher.update(std.mem.asBytes(&aliases_count));
        hasher.update(std.mem.asBytes(&pending_count));
        hasher.update(std.mem.asBytes(&owners_count));

        return hasher.final();
    }

    pub fn getState(self: *const Store, region: VarId) ?ResourceState {
        const root = self.canonical(region);
        return self.resources.get(root);
    }

    /// The container holds the resource. Any other value that goes into a container, such as an
    /// allocator or a borrowed slice, is not owned: a release of the container does not end it.
    pub fn recordOwnership(self: *Store, resource: VarId, container: VarId, how: Owner.How) !void {
        const resource_root = self.canonical(resource);
        // The store knows one level of owners. What `h` owns in `outer = .{ .h = h }` can be released
        // through either of them.
        if (!self.isLive(resource_root)) return self.loseTrackOfOwned(resource_root);
        const container_root = self.canonical(container);
        if (resource_root == container_root) return;
        try self.owners.put(resource_root, .{ .container = container_root, .how = how });
    }

    fn loseTrackOfOwned(self: *Store, container_root: VarId) void {
        var iter = self.owners.iterator();
        while (iter.next()) |entry| {
            if (entry.value_ptr.container != container_root) continue;
            if (self.resources.getPtr(entry.key_ptr.*)) |state| state.* = .unknown;
            self.owners.removeByPtr(entry.key_ptr);
        }
    }

    fn isLive(self: *const Store, root: VarId) bool {
        return switch (self.resources.get(root) orelse return false) {
            .allocated, .open => true,
            .unknown, .freed, .closed, .non_allocated, .released_on_some_path => false,
        };
    }

    pub fn isOwner(self: *const Store, container: VarId) bool {
        const root = self.canonical(container);
        var owners = self.owners.valueIterator();
        while (owners.next()) |owner| {
            if (owner.container == root) return true;
        }
        return false;
    }

    pub fn isOwnedBy(self: *const Store, resource: VarId, container: VarId) bool {
        const owner = self.owners.get(self.canonical(resource)) orelse return false;
        return owner.container == self.canonical(container);
    }

    fn removeOwnershipFor(self: *Store, region: VarId) void {
        const root = self.canonical(region);
        _ = self.owners.remove(root);

        var iter = self.owners.iterator();
        while (iter.next()) |entry| {
            if (entry.value_ptr.container == root) {
                self.owners.removeByPtr(entry.key_ptr);
            }
        }
    }

    /// Like `escapeOwned`, but a resource with a pending `defer` stays with the function.
    pub fn escapeOwnedWithoutDefer(self: *Store, container: VarId) std.mem.Allocator.Error!void {
        const container_root = self.canonical(container);
        var to_escape: std.ArrayList(VarId) = .empty;
        defer to_escape.deinit(self.allocator);
        var iter = self.owners.iterator();
        while (iter.next()) |entry| {
            if (entry.value_ptr.container == container_root and !self.hasPendingRelease(entry.key_ptr.*)) {
                try to_escape.append(self.allocator, entry.key_ptr.*);
            }
        }
        for (to_escape.items) |resource| self.escapeRegion(resource);
    }

    pub fn escapeOwned(self: *Store, container: VarId) std.mem.Allocator.Error!void {
        const container_root = self.canonical(container);
        var to_escape: std.ArrayList(VarId) = .empty;
        defer to_escape.deinit(self.allocator);

        var iter = self.owners.iterator();
        while (iter.next()) |entry| {
            if (entry.value_ptr.container == container_root) {
                try to_escape.append(self.allocator, entry.key_ptr.*);
            }
        }

        for (to_escape.items) |resource| {
            self.escapeRegion(resource);
        }
    }

    pub fn markAllocated(self: *Store, region: VarId) !void {
        _ = self.aliases.remove(region);
        _ = self.pending_releases.remove(region);
        self.removeOwnershipFor(region);
        try self.resources.put(region, .allocated);
    }

    pub fn markOpened(self: *Store, region: VarId) !void {
        _ = self.aliases.remove(region);
        _ = self.pending_releases.remove(region);
        self.removeOwnershipFor(region);
        try self.resources.put(region, .open);
    }

    /// The state of the resource is not known any more.
    pub fn markUnknown(self: *Store, region: VarId) !void {
        try self.resources.put(self.canonical(region), .unknown);
    }

    pub fn markNonAllocated(self: *Store, region: VarId) !void {
        _ = self.aliases.remove(region);
        _ = self.pending_releases.remove(region);
        self.removeOwnershipFor(region);
        try self.resources.put(region, .non_allocated);
    }

    pub fn resetRegion(self: *Store, region: VarId) void {
        if (self.aliases.get(region)) |_| {
            _ = self.aliases.remove(region);
            return;
        }
        const root = self.canonical(region);
        var has_alias = false;
        var new_root: VarId = root;
        var iter = self.aliases.iterator();
        while (iter.next()) |entry| {
            if (entry.value_ptr.* == root) {
                if (!has_alias) {
                    has_alias = true;
                    new_root = entry.key_ptr.*;
                } else if (ids.varIndex(entry.key_ptr.*) < ids.varIndex(new_root)) {
                    new_root = entry.key_ptr.*;
                }
            }
        }

        if (!has_alias) {
            self.removeOwnershipFor(root);
            _ = self.resources.remove(root);
            _ = self.pending_releases.remove(root);
            return;
        }

        if (self.resources.get(root)) |state| {
            _ = self.resources.remove(root);
            _ = self.resources.remove(new_root);
            self.resources.put(new_root, state) catch {
                _ = self.resources.remove(new_root);
            };
        } else {
            _ = self.resources.remove(new_root);
        }

        // After `winner = item;`, `winner` owns what `item` owned.
        if (self.owners.get(root)) |owner| {
            _ = self.owners.remove(root);
            // The removed entry leaves room for this one.
            self.owners.putAssumeCapacity(new_root, owner);
        }
        var owners = self.owners.valueIterator();
        while (owners.next()) |owner| if (owner.container == root) {
            owner.container = new_root;
        };

        if (self.pending_releases.get(root)) |action| {
            _ = self.pending_releases.remove(root);
            _ = self.pending_releases.remove(new_root);
            self.pending_releases.put(new_root, action) catch {
                _ = self.pending_releases.remove(new_root);
            };
        } else {
            _ = self.pending_releases.remove(new_root);
        }

        var update_iter = self.aliases.iterator();
        while (update_iter.next()) |entry| {
            if (entry.value_ptr.* == root) {
                entry.value_ptr.* = new_root;
            }
        }
        _ = self.aliases.remove(new_root);
    }

    pub fn escapeRegion(self: *Store, region: VarId) void {
        const root = self.canonical(region);
        self.removeOwnershipFor(root);
        _ = self.resources.remove(root);
        _ = self.pending_releases.remove(root);
        _ = self.aliases.remove(region);
    }

    pub fn escapeByName(self: *Store, tree: *const std.zig.Ast, name: []const u8) std.mem.Allocator.Error!void {
        var to_remove: std.ArrayList(VarId) = .empty;
        defer to_remove.deinit(self.allocator);

        const token_tags = tree.tokens.items(.tag);
        var iter = self.resources.iterator();
        while (iter.next()) |entry| {
            const token = ids.varToken(entry.key_ptr.*) orelse continue;
            if (token >= token_tags.len or token_tags[token] != .identifier) continue;
            if (std.mem.eql(u8, tree.tokenSlice(token), name)) {
                try to_remove.append(self.allocator, entry.key_ptr.*);
            }
        }

        for (to_remove.items) |key| {
            _ = self.resources.remove(key);
            _ = self.pending_releases.remove(key);
            _ = self.aliases.remove(key);
            self.removeOwnershipFor(key);
        }
    }

    pub fn markFreed(self: *Store, region: VarId, call_token: ?u32) !void {
        const root = self.canonical(region);
        if (self.resources.get(root)) |state| {
            switch (state) {
                .freed, .released_on_some_path => try self.recordViolation(root, .double_free, call_token),
                .non_allocated => try self.recordViolation(root, .free_without_alloc, call_token),
                .open, .closed => try self.recordViolation(root, .free_without_alloc, call_token),
                .allocated, .unknown => {},
            }
        }
        try self.resources.put(root, .freed);
        self.removeOwnershipFor(root);
    }

    pub fn markClosed(self: *Store, region: VarId, call_token: ?u32) !void {
        const root = self.canonical(region);
        if (self.resources.get(root)) |state| {
            switch (state) {
                .closed, .released_on_some_path => try self.recordViolation(root, .double_close, call_token),
                .open, .unknown => {},
                .non_allocated, .allocated, .freed => try self.recordViolation(root, .close_without_open, call_token),
            }
        }
        try self.resources.put(root, .closed);
        self.closeWrapped(root);
        self.removeOwnershipFor(root);
    }

    /// Closing `File{ .handle = fd }` closes `fd`.
    fn closeWrapped(self: *Store, handle: VarId) void {
        var iter = self.owners.iterator();
        while (iter.next()) |entry| {
            if (entry.value_ptr.container != handle) continue;
            const state = self.resources.getPtr(entry.key_ptr.*) orelse continue;
            if (state.* == .open) state.* = switch (entry.value_ptr.how) {
                .holds => .closed,
                .may_hold => .unknown,
            };
        }
    }

    /// Adds the pending releases of `other`, which scanned another branch of the same deferred code.
    pub fn adoptPendingReleases(self: *Store, other: *const Store) !void {
        var iter = other.pending_releases.iterator();
        while (iter.next()) |entry| {
            const slot = try self.pending_releases.getOrPut(entry.key_ptr.*);
            if (!slot.found_existing) slot.value_ptr.* = entry.value_ptr.*;
        }
    }

    pub fn markUsed(self: *Store, region: VarId, call_token: ?u32) !void {
        const root = self.canonical(region);
        if (self.resources.get(root)) |state| {
            switch (state) {
                .freed => try self.recordViolation(root, .use_after_free, call_token),
                .closed => try self.recordViolation(root, .use_after_close, call_token),
                else => {},
            }
        }
    }

    pub fn markFreeOwned(self: *Store, container: VarId, call_token: ?u32) !void {
        const container_root = self.canonical(container);
        var held: std.ArrayList(VarId) = .empty;
        defer held.deinit(self.allocator);

        var iter = self.owners.iterator();
        while (iter.next()) |entry| {
            if (entry.value_ptr.container != container_root) continue;
            switch (entry.value_ptr.how) {
                .holds => try held.append(self.allocator, entry.key_ptr.*),
                // The container may have released it.
                .may_hold => if (self.isLive(entry.key_ptr.*)) try self.markUnknown(entry.key_ptr.*),
            }
        }

        // The state can have changed since the container got the resource.
        for (held.items) |resource| switch (self.resources.get(resource) orelse continue) {
            .allocated => try self.markFreed(resource, call_token),
            .open => try self.markClosed(resource, call_token),
            .unknown, .freed, .closed, .non_allocated, .released_on_some_path => {},
        };
    }

    pub fn markPendingRelease(self: *Store, region: VarId, pending: PendingRelease) !void {
        const slot = try self.pending_releases.getOrPut(self.canonical(region));
        if (!slot.found_existing or pending.action != .on_error) slot.value_ptr.* = pending;
    }

    /// Reports each resource that is still allocated or open at the exit of the function.
    /// `part_tokens` has the places of the resources that are parts of a variable.
    pub fn recordLeaks(self: *Store, part_tokens: *const PartTokens) !void {
        var iter = self.resources.iterator();
        while (iter.next()) |entry| switch (entry.value_ptr.*) {
            .allocated, .open => {
                // `defer if (buf.len > 0) free(buf);` leaves out what needs no release. The engine
                // does not know how the condition and the resource belong together.
                if (self.hasPendingRelease(entry.key_ptr.*)) continue;
                const token = ids.varToken(entry.key_ptr.*) orelse part_tokens.get(entry.key_ptr.*);
                try self.recordViolation(entry.key_ptr.*, .resource_leak, token);
            },
            .unknown, .freed, .non_allocated, .closed, .released_on_some_path => {},
        };
    }

    pub fn forgetViolations(self: *Store) void {
        self.violations.clearRetainingCapacity();
    }

    pub fn violationCount(self: *const Store) usize {
        return self.violations.items.len;
    }

    pub fn getViolations(self: *const Store) []const StoreViolation {
        return self.violations.items;
    }

    /// The released resources get an unknown state.
    pub fn forgetReleased(self: *Store) void {
        var states = self.resources.valueIterator();
        while (states.next()) |state| {
            if (state.isReleased()) state.* = .unknown;
        }
    }

    /// It is not known whether the function returns an error here, and with it whether the
    /// `errdefer` statements run. So nothing is known about what they release.
    pub fn forgetErrdeferred(self: *Store) void {
        var iter = self.pending_releases.iterator();
        while (iter.next()) |entry| {
            if (entry.value_ptr.action != .on_error) continue;
            if (self.resources.getPtr(entry.key_ptr.*)) |state| state.* = .unknown;
        }
    }

    /// True when the region is released on some path that leads here.
    pub fn isReleased(self: *const Store, region: VarId) bool {
        return (self.getState(region) orelse return false).isReleased();
    }

    pub fn hasLiveResource(self: *const Store) bool {
        var states = self.resources.valueIterator();
        while (states.next()) |state| {
            if (state.* == .allocated or state.* == .open) return true;
        }
        return false;
    }

    /// True when a deferred statement releases the region where its block ends, without a condition.
    fn releasesLater(self: *const Store, region: VarId) bool {
        const pending = self.pending_releases.get(self.canonical(region)) orelse return false;
        return pending.is_certain;
    }

    /// True when a `defer` releases the region. An `errdefer` does not count: without an error, the
    /// region goes to somebody else.
    pub fn hasPendingRelease(self: *const Store, region: VarId) bool {
        const pending = self.pending_releases.get(self.canonical(region)) orelse return false;
        return pending.action != .on_error;
    }

    /// The block whose end frees `region` through a `defer`, if there is one.
    pub fn pendingFreeScope(self: *const Store, region: VarId) ?u32 {
        const pending = self.pending_releases.get(self.canonical(region)) orelse return null;
        return if (pending.action == .free) pending.scope_node else null;
    }

    /// Record that `resource` was just appended into a container declared in a
    /// scope that outlives the defer-free queued on `resource`. The defer will
    /// fire at block exit, leaving the container holding a dangling slice.
    pub fn recordDeferFreesEscapee(self: *Store, resource: VarId, call_token: ?u32) !void {
        const root = self.canonical(resource);
        try self.recordViolation(root, .defer_frees_escapee, call_token);
    }

    fn recordViolation(self: *Store, region: VarId, kind: StoreViolationKind, call_token: ?u32) !void {
        const violation = StoreViolation{
            .region = region,
            .kind = kind,
            .call_token = call_token,
        };
        for (self.violations.items) |existing| {
            if (existing.eql(violation)) return;
        }
        try self.violations.append(self.allocator, violation);
    }

    /// Whether the store has an entry that `resetRegion` or `escapeRegion` would change.
    pub fn mentions(self: *const Store, region: VarId) bool {
        if (self.aliases.contains(region) or self.resources.contains(region) or
            self.pending_releases.contains(region) or self.owners.contains(region)) return true;
        var owners = self.owners.valueIterator();
        while (owners.next()) |owner| if (owner.container == region) return true;
        var targets = self.aliases.valueIterator();
        while (targets.next()) |target| if (target.* == region) return true;
        return false;
    }

    fn canonical(self: *const Store, region: VarId) VarId {
        var current = region;
        var next_opt = self.aliases.get(current);
        while (next_opt) |next| : (next_opt = self.aliases.get(current)) {
            if (next == current) break;
            current = next;
        }
        return current;
    }

    /// Whether `forgetVariables` would change something.
    pub fn hasForgettable(self: *const Store, unnamed: Unnamed, finds_leaks: bool) bool {
        var aliases = self.aliases.iterator();
        while (aliases.next()) |entry| {
            if (unnamed.contains(entry.key_ptr.*) or self.isForgettable(entry.value_ptr.*, unnamed)) return true;
        }
        var regions = self.resources.keyIterator();
        while (regions.next()) |region| {
            if (self.isForgettable(region.*, unnamed) or finds_leaks and self.isLost(region.*, unnamed)) return true;
        }
        var pending = self.pending_releases.keyIterator();
        while (pending.next()) |region| if (self.isForgettable(region.*, unnamed)) return true;
        return false;
    }

    /// Nothing can release the live resource any more: it has no other name and no owner. A field or
    /// an element does not count, because its name can depend on an index that ends before its holder.
    fn isLost(self: *const Store, region: VarId, unnamed: Unnamed) bool {
        if (ids.varToken(region) == null or !unnamed.contains(region) or !self.isLive(region)) return false;
        if (self.owners.get(region)) |owner| {
            if (!unnamed.contains(owner.container) or self.hasOtherName(owner.container, unnamed)) return false;
        }
        return !self.hasOtherName(region, unnamed);
    }

    fn hasOtherName(self: *const Store, root: VarId, unnamed: Unnamed) bool {
        var aliases = self.aliases.iterator();
        while (aliases.next()) |entry| {
            if (entry.value_ptr.* == root and !unnamed.contains(entry.key_ptr.*)) return true;
        }
        return false;
    }

    /// A live resource stays: it leaks when nothing else releases it.
    fn isForgettable(self: *const Store, region: VarId, unnamed: Unnamed) bool {
        return unnamed.contains(region) and !self.isLive(region);
    }

    /// The variables of `unnamed` name no resource any more. A resource that has another name keeps
    /// its state under that one. With `finds_leaks`, a resource that is lost is reported here and not
    /// at the exit of the function, so that the paths with and without it are one again.
    pub fn forgetVariables(self: *Store, unnamed: Unnamed, finds_leaks: bool) std.mem.Allocator.Error!void {
        var forgettable: std.ArrayList(VarId) = .empty;
        defer forgettable.deinit(self.allocator);
        if (finds_leaks) {
            var live = self.resources.keyIterator();
            while (live.next()) |region| if (self.isLost(region.*, unnamed)) try forgettable.append(self.allocator, region.*);
            for (forgettable.items) |region| {
                if (!self.hasPendingRelease(region)) try self.recordViolation(region, .resource_leak, ids.varToken(region));
                _ = self.resources.remove(region);
            }
        }
        var aliases = self.aliases.iterator();
        while (aliases.next()) |entry| {
            if (self.isForgettable(entry.value_ptr.*, unnamed)) try forgettable.append(self.allocator, entry.value_ptr.*);
            if (unnamed.contains(entry.key_ptr.*)) self.aliases.removeByPtr(entry.key_ptr);
        }
        var regions = self.resources.keyIterator();
        while (regions.next()) |region| if (self.isForgettable(region.*, unnamed)) try forgettable.append(self.allocator, region.*);
        var pending = self.pending_releases.keyIterator();
        while (pending.next()) |region| if (self.isForgettable(region.*, unnamed)) try forgettable.append(self.allocator, region.*);
        for (forgettable.items) |region| self.resetRegion(region);
    }

    pub fn aliasRegion(self: *Store, alias: VarId, target: VarId) !void {
        const root = self.canonical(target);
        try self.aliases.put(alias, root);
        _ = self.resources.remove(alias);
        _ = self.pending_releases.remove(alias);
        _ = self.owners.remove(alias);
    }

    /// Widening operator for stores.
    /// Used at widening points to ensure convergence.
    /// - Resources: keep only if both agree, else set to `unknown`.
    /// - Aliases/owners/pending releases: keep only if both agree, else drop.
    /// - Violations: union with dedup (never lose observed violations).
    pub fn widen(self: *const Store, other: *const Store, allocator: std.mem.Allocator) !Store {
        var result = Store.init(allocator);
        errdefer result.deinit();

        // Resources: keep if both agree, else set to unknown, or to a release on some path
        var self_res_iter = self.resources.iterator();
        while (self_res_iter.next()) |entry| {
            const region = entry.key_ptr.*;
            const self_state = entry.value_ptr.*;

            const other_state = other.resources.get(region);
            const is_released = self_state.isReleased() or (other_state != null and other_state.?.isReleased());
            try result.resources.put(region, if (self_state == other_state)
                self_state
            else if (is_released and self.releasesLater(region) and other.releasesLater(region))
                .released_on_some_path
            else
                .unknown);
        }

        var other_res_iter = other.resources.iterator();
        while (other_res_iter.next()) |entry| {
            const region = entry.key_ptr.*;
            if (self.resources.contains(region)) continue;
            const is_second = entry.value_ptr.isReleased() and self.releasesLater(region) and other.releasesLater(region);
            try result.resources.put(region, if (is_second) .released_on_some_path else .unknown);
        }

        // Aliases: keep only if both agree
        var self_alias_iter = self.aliases.iterator();
        while (self_alias_iter.next()) |entry| {
            const alias = entry.key_ptr.*;
            const self_target = entry.value_ptr.*;

            if (other.aliases.get(alias)) |other_target| {
                if (self_target == other_target) {
                    try result.aliases.put(alias, self_target);
                }
            }
        }

        // Pending releases: keep only if both agree
        var self_def_iter = self.pending_releases.iterator();
        while (self_def_iter.next()) |entry| {
            const region = entry.key_ptr.*;
            const self_entry = entry.value_ptr.*;

            if (other.pending_releases.get(region)) |other_entry| {
                if (self_entry == other_entry) {
                    try result.pending_releases.put(region, self_entry);
                }
            }
        }

        // Owners: keep only if both agree
        var self_owners_iter = self.owners.iterator();
        while (self_owners_iter.next()) |entry| {
            const resource = entry.key_ptr.*;
            const self_owner = entry.value_ptr.*;

            if (other.owners.get(resource)) |other_owner| {
                if (self_owner.eql(other_owner)) {
                    try result.owners.put(resource, self_owner);
                }
            }
        }

        // Violations: union with dedup (never lose observed violations)
        for (self.violations.items) |violation| {
            var found = false;
            for (result.violations.items) |existing| {
                if (existing.eql(violation)) {
                    found = true;
                    break;
                }
            }
            if (!found) {
                try result.violations.append(allocator, violation);
            }
        }

        for (other.violations.items) |violation| {
            var found = false;
            for (result.violations.items) |existing| {
                if (existing.eql(violation)) {
                    found = true;
                    break;
                }
            }
            if (!found) {
                try result.violations.append(allocator, violation);
            }
        }

        return result;
    }

    /// Returns true if `self` is at least as general as `other`, so that the paths behind `other`
    /// need no analysis of their own. An unknown or a missing resource is not more general than a
    /// live or a released one: only the path with the live one can leak it, and only the path with
    /// the released one can release it again.
    pub fn subsumes(self: *const Store, other: *const Store) bool {
        var res_iter = self.resources.iterator();
        while (res_iter.next()) |entry| {
            const region = entry.key_ptr.*;
            const self_state = entry.value_ptr.*;
            const other_state = other.resources.get(region) orelse .unknown;
            switch (self_state) {
                .unknown, .released_on_some_path => {},
                else => if (self_state != other_state) return false,
            }
        }

        var other_iter = other.resources.iterator();
        while (other_iter.next()) |entry| {
            const region = entry.key_ptr.*;
            const self_state = self.resources.get(region) orelse ResourceState.unknown;
            if (other.isLive(region) and self_state != entry.value_ptr.*) return false;
            if (entry.value_ptr.isReleased() and !self_state.isReleased()) return false;
        }

        var alias_iter = self.aliases.iterator();
        while (alias_iter.next()) |entry| {
            const alias = entry.key_ptr.*;
            const self_target = entry.value_ptr.*;
            const other_target = other.aliases.get(alias) orelse return false;
            if (self_target != other_target) return false;
        }

        var pending_iter = self.pending_releases.iterator();
        while (pending_iter.next()) |entry| {
            const region = entry.key_ptr.*;
            const self_entry = entry.value_ptr.*;
            const other_entry = other.pending_releases.get(region) orelse return false;
            if (self_entry != other_entry) return false;
        }

        var owners_iter = self.owners.iterator();
        while (owners_iter.next()) |entry| {
            const resource = entry.key_ptr.*;
            const self_owner = entry.value_ptr.*;
            const other_owner = other.owners.get(resource) orelse return false;
            if (!self_owner.eql(other_owner)) return false;
        }

        for (other.violations.items) |violation| {
            var found = false;
            for (self.violations.items) |existing| {
                if (existing.eql(violation)) {
                    found = true;
                    break;
                }
            }
            if (!found) return false;
        }

        return true;
    }
};

test "Store tracks allocation/free transitions" {
    const testing = std.testing;
    const allocator = testing.allocator;

    var store = Store.init(allocator);
    defer store.deinit();

    const region = ids.varId(10);

    try store.markAllocated(region);
    try testing.expectEqual(ResourceState.allocated, store.getState(region).?);

    try store.markFreed(region, 1);
    try testing.expectEqual(ResourceState.freed, store.getState(region).?);
    try testing.expectEqual(@as(usize, 0), store.violationCount());
}

test "Store records double free violations" {
    const testing = std.testing;
    const allocator = testing.allocator;

    var store = Store.init(allocator);
    defer store.deinit();

    const region = ids.varId(11);

    try store.markAllocated(region);
    try store.markFreed(region, 1);
    try store.markFreed(region, 2);

    try testing.expectEqual(ResourceState.freed, store.getState(region).?);
    try testing.expectEqual(@as(usize, 1), store.violationCount());
    try testing.expectEqual(StoreViolationKind.double_free, store.getViolations()[0].kind);
}

test "Store records free without alloc violations" {
    const testing = std.testing;
    const allocator = testing.allocator;

    var store = Store.init(allocator);
    defer store.deinit();

    const region = ids.varId(13);

    try store.markNonAllocated(region);
    try store.markFreed(region, 1);

    try testing.expectEqual(ResourceState.freed, store.getState(region).?);
    try testing.expectEqual(@as(usize, 1), store.violationCount());
    try testing.expectEqual(StoreViolationKind.free_without_alloc, store.getViolations()[0].kind);
}

test "Store records close without open violations" {
    const testing = std.testing;
    const allocator = testing.allocator;

    var store = Store.init(allocator);
    defer store.deinit();

    const region = ids.varId(14);

    try store.markNonAllocated(region);
    try store.markClosed(region, 1);

    try testing.expectEqual(ResourceState.closed, store.getState(region).?);
    try testing.expectEqual(@as(usize, 1), store.violationCount());
    try testing.expectEqual(StoreViolationKind.close_without_open, store.getViolations()[0].kind);
}

test "Store records use after free violations" {
    const testing = std.testing;
    const allocator = testing.allocator;

    var store = Store.init(allocator);
    defer store.deinit();

    const region = ids.varId(15);

    try store.markAllocated(region);
    try store.markFreed(region, 1);
    try store.markUsed(region, 2);

    try testing.expectEqual(@as(usize, 1), store.violationCount());
    try testing.expectEqual(StoreViolationKind.use_after_free, store.getViolations()[0].kind);
}

test "Store preserves alias state when resetting root" {
    const testing = std.testing;
    const allocator = testing.allocator;

    var store = Store.init(allocator);
    defer store.deinit();

    const root = ids.varId(21);
    const alias_a = ids.varId(22);
    const alias_b = ids.varId(23);

    try store.markAllocated(root);
    try store.aliasRegion(alias_a, root);
    try store.aliasRegion(alias_b, root);

    store.resetRegion(root);

    try testing.expectEqual(ResourceState.allocated, store.getState(alias_a).?);
    try testing.expectEqual(ResourceState.allocated, store.getState(alias_b).?);
    try testing.expect(store.getState(root) == null);
}

test "Store records leaks for allocated resources" {
    const testing = std.testing;
    const allocator = testing.allocator;

    var store = Store.init(allocator);
    defer store.deinit();

    const region = ids.varId(16);

    try store.markAllocated(region);
    var no_parts = PartTokens.init(std.testing.allocator);
    defer no_parts.deinit();
    try store.recordLeaks(&no_parts);

    try testing.expectEqual(@as(usize, 1), store.violationCount());
    try testing.expectEqual(StoreViolationKind.resource_leak, store.getViolations()[0].kind);
}

test "Store hash accounts for repeated violations" {
    const testing = std.testing;
    const allocator = testing.allocator;

    var store = Store.init(allocator);
    defer store.deinit();

    const region = ids.varId(12);

    try store.markAllocated(region);
    try store.markFreed(region, 1);
    try store.markFreed(region, 2);
    const hash_after_double = store.computeHash();

    try store.markFreed(region, 3);
    const hash_after_triple = store.computeHash();

    try testing.expect(hash_after_double != hash_after_triple);
}

test "Store widen resources agreement" {
    const testing = std.testing;
    const allocator = testing.allocator;

    var store1 = Store.init(allocator);
    defer store1.deinit();

    var store2 = Store.init(allocator);
    defer store2.deinit();

    const region1 = ids.varId(30);
    const region2 = ids.varId(31);
    const region3 = ids.varId(32);

    // Same state in both
    try store1.markAllocated(region1);
    try store2.markAllocated(region1);

    // Different states
    try store1.markAllocated(region2);
    try store2.markFreed(region2, 1);

    // Only in store1
    try store1.markOpened(region3);

    var widened = try store1.widen(&store2, allocator);
    defer widened.deinit();

    // region1: both agree -> allocated
    try testing.expectEqual(ResourceState.allocated, widened.getState(region1).?);

    // region2: disagree -> unknown
    try testing.expectEqual(ResourceState.unknown, widened.getState(region2).?);

    // region3: only in store1 -> unknown
    try testing.expectEqual(ResourceState.unknown, widened.getState(region3).?);
}

test "Store widen violations union" {
    const testing = std.testing;
    const allocator = testing.allocator;

    var store1 = Store.init(allocator);
    defer store1.deinit();

    var store2 = Store.init(allocator);
    defer store2.deinit();

    const region1 = ids.varId(40);
    const region2 = ids.varId(41);

    // Violation in store1
    try store1.markAllocated(region1);
    try store1.markFreed(region1, 1);
    try store1.markFreed(region1, 2); // double_free

    // Different violation in store2
    try store2.markAllocated(region2);
    try store2.markFreed(region2, 3);
    try store2.markUsed(region2, 4); // use_after_free

    try testing.expectEqual(@as(usize, 1), store1.violationCount());
    try testing.expectEqual(@as(usize, 1), store2.violationCount());

    var widened = try store1.widen(&store2, allocator);
    defer widened.deinit();

    // Both violations should be present
    try testing.expectEqual(@as(usize, 2), widened.violationCount());
}

test "Store widen aliases keep only agreement" {
    const testing = std.testing;
    const allocator = testing.allocator;

    var store1 = Store.init(allocator);
    defer store1.deinit();

    var store2 = Store.init(allocator);
    defer store2.deinit();

    const root1 = ids.varId(50);
    const root2 = ids.varId(51);
    const alias1 = ids.varId(52);
    const alias2 = ids.varId(53);

    // Same alias in both
    try store1.markAllocated(root1);
    try store2.markAllocated(root1);
    try store1.aliasRegion(alias1, root1);
    try store2.aliasRegion(alias1, root1);

    // Different alias targets
    try store1.markAllocated(root2);
    try store2.markAllocated(root2);
    try store1.aliasRegion(alias2, root1);
    try store2.aliasRegion(alias2, root2);

    var widened = try store1.widen(&store2, allocator);
    defer widened.deinit();

    // alias1 should be preserved (same target)
    try testing.expectEqual(root1, widened.aliases.get(alias1).?);

    // alias2 should be dropped (different targets)
    try testing.expect(widened.aliases.get(alias2) == null);
}

test "Store widen empty stores" {
    const testing = std.testing;
    const allocator = testing.allocator;

    var store1 = Store.init(allocator);
    defer store1.deinit();

    var store2 = Store.init(allocator);
    defer store2.deinit();

    var widened = try store1.widen(&store2, allocator);
    defer widened.deinit();

    try testing.expectEqual(@as(usize, 0), widened.resources.count());
    try testing.expectEqual(@as(usize, 0), widened.aliases.count());
    try testing.expectEqual(@as(usize, 0), widened.violationCount());
}

test "Store subsumes preserves violations" {
    const testing = std.testing;
    const allocator = testing.allocator;

    var general = Store.init(allocator);
    defer general.deinit();

    var specific = Store.init(allocator);
    defer specific.deinit();

    const region = ids.varId(99);
    try specific.markFreed(region, 1);
    try general.markFreed(region, 1);

    try testing.expect(general.subsumes(&specific));

    try specific.markFreed(region, 2);

    try testing.expect(!general.subsumes(&specific));

    try general.markFreed(region, 2);

    try testing.expect(general.subsumes(&specific));
}

test "a store that does not know a resource does not subsume one that can misuse it" {
    const testing = std.testing;
    const allocator = testing.allocator;
    const region = ids.varId(99);

    var missing = Store.init(allocator);
    defer missing.deinit();
    var unknown = Store.init(allocator);
    defer unknown.deinit();
    try unknown.markUnknown(region);

    var allocated = Store.init(allocator);
    defer allocated.deinit();
    try allocated.markAllocated(region);
    var opened = Store.init(allocator);
    defer opened.deinit();
    try opened.markOpened(region);

    var freed = Store.init(allocator);
    defer freed.deinit();
    try freed.markFreed(region, 1);

    for ([_]*const Store{ &allocated, &opened, &freed }) |known| {
        try testing.expect(!missing.subsumes(known));
        try testing.expect(!unknown.subsumes(known));
        try testing.expect(known.subsumes(known));
    }
}

test "Store clone copies every component and is independent of the source" {
    const testing = std.testing;
    const allocator = testing.allocator;

    var store = Store.init(allocator);
    defer store.deinit();

    const a = ids.varId(10);
    const b = ids.varId(11);
    const c = ids.varId(12);
    const container = ids.varId(13);
    const alias = ids.varId(14);

    try store.markAllocated(a);
    try store.markAllocated(b);
    try store.markFreed(b, 1);
    try store.markFreed(b, 2); // double free: one violation
    try store.markAllocated(c);
    try store.markPendingRelease(c, .{ .scope_node = 7, .action = .free, .is_certain = true });
    try store.recordOwnership(a, container, .holds);
    try store.aliasRegion(alias, a);

    var copy = try store.clone();
    defer copy.deinit();

    try testing.expect(store.eql(&copy));
    try testing.expectEqual(store.computeHash(), copy.computeHash());
    try testing.expectEqual(@as(usize, 1), copy.violationCount());
    try testing.expectEqual(ResourceState.freed, copy.getState(b).?);
    try testing.expectEqual(@as(?u32, 7), copy.pendingFreeScope(c));
    try testing.expectEqual(container, copy.owners.get(a).?.container);
    try testing.expectEqual(a, copy.aliases.get(alias).?);

    try store.markFreed(a, 5);
    try testing.expectEqual(ResourceState.allocated, copy.getState(a).?);
    try testing.expect(!store.eql(&copy));
}

test "a store mentions each variable that a reset or an escape would change" {
    const testing = std.testing;
    const resource = ids.varId(1);
    const alias = ids.varId(2);
    const container = ids.varId(3);
    const target = ids.varId(4);
    const alias_of_target = ids.varId(5);

    var store = Store.init(testing.allocator);
    defer store.deinit();
    try store.markAllocated(resource);
    try store.aliasRegion(alias, resource);
    try store.recordOwnership(resource, container, .holds);
    try store.aliasRegion(alias_of_target, target);

    for ([_]VarId{ resource, alias, container, target, alias_of_target }) |region| {
        try testing.expect(store.mentions(region));
        var changed = try store.clone();
        defer changed.deinit();
        changed.resetRegion(region);
        try testing.expect(!changed.eql(&store));
    }

    const other = ids.varId(6);
    try testing.expect(!store.mentions(other));
    var same = try store.clone();
    defer same.deinit();
    same.resetRegion(other);
    same.escapeRegion(other);
    try testing.expect(same.eql(&store));
}
