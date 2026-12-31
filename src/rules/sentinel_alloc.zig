const std = @import("std");
const Ast = std.zig.Ast;
const Rule = @import("../rule.zig").Rule;
const Source = @import("../source.zig").Source;
const Diagnostic = @import("../diagnostic.zig").Diagnostic;
const RuleError = @import("../rule.zig").RuleError;
const ast_walk = @import("../ast_walk.zig");
const type_exprs = @import("../analysis/type_exprs.zig");
const control_flow = @import("../analysis/control_flow.zig");
const bindings_mod = @import("../bindings.zig");
const types = @import("../semantic/types.zig");

const DeclId = bindings_mod.DeclId;

/// Detects sentinel-terminated allocations that lose their sentinel.
///
/// Sentinel-terminated allocations (e.g., `[:0]u8`) allocate `len + 1` bytes but the slice
/// length is `len`. The allocator frees them correctly while the slice type keeps the
/// sentinel. A slice type without it (e.g., `[]u8`) loses the last byte, and freeing such a
/// slice is an allocation size mismatch.
///
/// The rule reports an allocation when a slice without the sentinel receives it, and nothing
/// that the rule sees keeps the sentinel or restores it. A use, a type or an allocator that it
/// does not know ends the search without a report.
pub const SentinelAllocRule = struct {
    pub const rule: Rule = .{
        .name = "sentinel-alloc",
        .checkFn = check,
    };

    const SentinelCallKind = enum {
        read_to_end_alloc_options, // sentinel is 5th param, optional
        alloc_with_options, // sentinel is 4th param, optional
        alloc_sentinel, // always sentinel
        dupe_z, // always null-terminated
        alloc_print_sentinel, // always sentinel
    };

    fn check(src: *Source, allocator: std.mem.Allocator, diagnostics: *std.ArrayList(Diagnostic)) RuleError!void {
        const file = try src.semantics();
        const tree = file.tree;

        var flow: ?Flow = null;
        defer if (flow) |*built| built.deinit();

        for (0..tree.nodes.len) |i| {
            const node: u32 = @intCast(i);
            const kind = sentinelCall(tree, node) orelse continue;
            if (flow == null) flow = try Flow.init(allocator, file);
            const built = if (flow) |*value| value else unreachable;
            if (!built.usesKnownAllocator(node, kind) or !try built.losesSentinel(node)) continue;

            const message = switch (kind) {
                .read_to_end_alloc_options => "readToEndAllocOptions with non-null sentinel allocates len+1 bytes; if stored as []u8, freeing will cause size mismatch",
                .alloc_with_options => "allocWithOptions with non-null sentinel allocates len+1 bytes; if stored as []T, freeing will cause size mismatch",
                .alloc_sentinel => "allocSentinel allocates len+1 bytes; if stored as []T, freeing will cause size mismatch",
                .dupe_z => "dupeZ allocates len+1 bytes for null terminator; if stored as []T, freeing will cause size mismatch",
                .alloc_print_sentinel => "allocPrintSentinel allocates len+1 bytes; if stored as []u8, freeing will cause size mismatch",
            };

            var buffer: [1]Ast.Node.Index = undefined;
            const call = tree.fullCall(&buffer, @enumFromInt(node)) orelse continue;
            const range = try src.nodeRangeOnLine(@enumFromInt(node), tree.nodeMainToken(call.ast.fn_expr));
            const diag = try Diagnostic.init(allocator, src.getFilePath(), rule.name, .warning, message, range);
            try diagnostics.append(allocator, diag);
        }
    }

    /// The kind of sentinel allocation that `node` calls, or null when it is none or its
    /// sentinel can be null.
    fn sentinelCall(tree: *const Ast, node: u32) ?SentinelCallKind {
        var buffer: [1]Ast.Node.Index = undefined;
        const call = tree.fullCall(&buffer, @enumFromInt(node)) orelse return null;
        const method = methodName(tree, call.ast.fn_expr) orelse return null;

        const names = [_]struct { []const u8, SentinelCallKind }{
            .{ "readToEndAllocOptions", .read_to_end_alloc_options },
            .{ "allocWithOptions", .alloc_with_options },
            .{ "allocSentinel", .alloc_sentinel },
            .{ "dupeZ", .dupe_z },
            .{ "allocPrintSentinel", .alloc_print_sentinel },
        };
        for (names) |entry| {
            if (std.mem.eql(u8, method, entry[0])) return entry[1];
        }
        return null;
    }

    fn methodName(tree: *const Ast, callee: Ast.Node.Index) ?[]const u8 {
        if (tree.nodeTag(callee) != .field_access) return null;
        return types.identifierName(tree, tree.nodeData(callee).node_and_token[1]);
    }

    /// Where the value of an allocation goes. Every table is built once for the file, and what
    /// happens to a local is computed once.
    const Flow = struct {
        allocator: std.mem.Allocator,
        file: *const types.File,
        parents: []u32,
        /// The identifiers that refer to declaration `d` are
        /// `use_nodes[use_starts[d]..use_starts[d + 1]]`.
        use_starts: []u32,
        use_nodes: []u32,
        /// By the name token of a declaration.
        decls: std.AutoHashMapUnmanaged(Ast.TokenIndex, DeclId) = .empty,
        /// By the labeled block that a `break` with a value leaves.
        breaks: std.AutoHashMapUnmanaged(u32, Breaks) = .empty,
        /// Answers of `isPlainValue`, by node.
        plain_values: std.AutoHashMapUnmanaged(u32, bool) = .empty,
        /// Answers of `parameterFate`.
        parameters: std.AutoHashMapUnmanaged(DeclId, Fate) = .empty,
        /// The locals that hold the allocation at hand, each once for each mode.
        holders: std.AutoArrayHashMapUnmanaged(Holder, void) = .empty,
        /// What happens to an allocation after a local received it.
        holder_fates: std.AutoHashMapUnmanaged(Holder, std.EnumSet(Fate)) = .empty,

        const Breaks = struct {
            values: std.ArrayList(u32) = .empty,
            /// A `break` depends on a condition that can be known at compile time, so its value
            /// may not take part in the type of the block.
            may_be_comptime_choice: bool = false,
        };

        /// What a value is, seen from the allocation.
        const Mode = enum {
            /// The result of the call: nothing else holds the memory.
            fresh,
            /// The same, as a slice without the sentinel.
            fresh_plain,
            /// The whole slice, with its sentinel type.
            sentinel,
            /// The whole slice without the sentinel.
            plain,
            /// A part of the slice.
            part,

            fn isFresh(self: Mode) bool {
                return self == .fresh or self == .fresh_plain;
            }

            fn withoutSentinel(self: Mode) Mode {
                return switch (self) {
                    .fresh, .fresh_plain => .fresh_plain,
                    .sentinel, .plain => .plain,
                    .part => .part,
                };
            }
        };

        const Holder = struct { decl: DeclId, mode: Mode };

        const Fate = enum {
            /// The use only looks at the value.
            borrowed,
            /// The use can keep the value, or give it to an owner that the rule cannot see.
            unknown,
            /// The value goes to an `extern fn`, which can keep the pointer or, for the C
            /// allocator, free it. A function that returns the value still owns it.
            foreign,
            /// The holder with the sentinel is freed, as it should be.
            freed,
            /// The function returns the value without its sentinel.
            returned,
            /// A field, an element or a container without the sentinel receives the value.
            stored,
            /// A slice without the sentinel is freed, or receives the value from the call.
            lost,
        };

        /// Container methods that keep their last argument.
        const element_methods = [_][]const u8{ "append", "appendAssumeCapacity", "push", "prepend", "insert", "add" };
        const entry_methods = [_][]const u8{ "put", "putNoClobber", "putAssumeCapacity", "putAssumeCapacityNoClobber" };

        fn init(allocator: std.mem.Allocator, file: *const types.File) std.mem.Allocator.Error!Flow {
            const tree = file.tree;
            const decl_count = file.bindings.declCount();

            const parents = try ast_walk.buildParentMap(allocator, tree);
            errdefer allocator.free(parents);
            const use_starts = try allocator.alloc(u32, decl_count + 1);
            errdefer allocator.free(use_starts);

            var total: u32 = 0;
            for (0..decl_count) |index| {
                use_starts[index] = total;
                total += file.bindings.useCount(@enumFromInt(index));
            }
            use_starts[decl_count] = total;
            const use_nodes = try allocator.alloc(u32, total);
            errdefer allocator.free(use_nodes);

            var self: Flow = .{
                .allocator = allocator,
                .file = file,
                .parents = parents,
                .use_starts = use_starts,
                .use_nodes = use_nodes,
            };
            errdefer self.deinitTables();
            try self.recordDeclsAndUses();
            try self.recordBreaks();
            return self;
        }

        fn deinit(self: *Flow) void {
            self.deinitTables();
            self.allocator.free(self.use_nodes);
            self.allocator.free(self.use_starts);
            self.allocator.free(self.parents);
        }

        fn deinitTables(self: *Flow) void {
            var breaks = self.breaks.valueIterator();
            while (breaks.next()) |entry| entry.values.deinit(self.allocator);
            self.breaks.deinit(self.allocator);
            self.decls.deinit(self.allocator);
            self.plain_values.deinit(self.allocator);
            self.parameters.deinit(self.allocator);
            self.holders.deinit(self.allocator);
            self.holder_fates.deinit(self.allocator);
        }

        fn recordDeclsAndUses(self: *Flow) std.mem.Allocator.Error!void {
            const bindings = self.file.bindings;
            const filled = try self.allocator.alloc(u32, bindings.declCount());
            defer self.allocator.free(filled);
            @memset(filled, 0);
            for (0..bindings.declCount()) |index| {
                const id: DeclId = @enumFromInt(index);
                try self.decls.put(self.allocator, bindings.decl(id).name_token, id);
            }
            for (self.file.tree.nodes.items(.tag), 0..) |tag, node| {
                if (tag != .identifier) continue;
                const index = @intFromEnum(bindings.resolve(@intCast(node)) orelse continue);
                self.use_nodes[self.use_starts[index] + filled[index]] = @intCast(node);
                filled[index] += 1;
            }
        }

        fn usesOf(self: *const Flow, id: DeclId) []const u32 {
            const index = @intFromEnum(id);
            return self.use_nodes[self.use_starts[index]..self.use_starts[index + 1]];
        }

        fn recordBreaks(self: *Flow) std.mem.Allocator.Error!void {
            const tree = self.file.tree;
            for (tree.nodes.items(.tag), 0..) |tag, node| {
                if (tag != .@"break") continue;
                const label_token, const value = tree.nodeData(@enumFromInt(node)).opt_token_and_opt_node;
                const label = tree.tokenSlice(label_token.unwrap() orelse continue);
                const value_node = value.unwrap() orelse continue;

                var may_be_comptime_choice = false;
                var current = self.parents[node];
                while (current != 0) : (current = self.parents[current]) {
                    if (self.mayBeComptimeChoice(current)) may_be_comptime_choice = true;
                    if (self.hasLabel(current, label)) break;
                } else continue;
                const entry = try self.breaks.getOrPut(self.allocator, current);
                if (!entry.found_existing) entry.value_ptr.* = .{};
                try entry.value_ptr.values.append(self.allocator, @intFromEnum(value_node));
                if (may_be_comptime_choice) entry.value_ptr.may_be_comptime_choice = true;
            }
        }

        /// True for a block with the label. A loop or a `switch` has other ways to end.
        fn hasLabel(self: *const Flow, node: u32, label: []const u8) bool {
            const tree = self.file.tree;
            if (!ast_walk.isBlockTag(tree.nodeTag(@enumFromInt(node)))) return false;
            const brace = tree.nodeMainToken(@enumFromInt(node));
            if (brace < 2 or tree.tokenTag(brace - 1) != .colon) return false;
            return std.mem.eql(u8, tree.tokenSlice(brace - 2), label);
        }

        /// True for a condition that is not seen to depend on a run-time value. When it is known
        /// at compile time, only one branch takes part in the type of the value.
        fn mayBeComptimeChoice(self: *const Flow, node: u32) bool {
            const tree = self.file.tree;
            const operand = switch (tree.nodeTag(@enumFromInt(node))) {
                .@"if", .if_simple => (tree.fullIf(@enumFromInt(node)) orelse return true).ast.cond_expr,
                .@"switch", .switch_comma => tree.switchFull(@enumFromInt(node)).ast.condition,
                .@"while", .while_simple, .while_cont => (tree.fullWhile(@enumFromInt(node)) orelse return true).ast.cond_expr,
                .@"for", .for_simple => return true,
                else => return false,
            };
            return !self.isRuntimeValue(operand, types.max_depth);
        }

        /// True when the value is read from a parameter or a `var`, or computed from one. The
        /// parameters of an `inline fn` can be known at compile time and do not count.
        fn isRuntimeValue(self: *const Flow, node: Ast.Node.Index, depth: u32) bool {
            if (depth == 0) return false;
            const tree = self.file.tree;
            switch (tree.nodeTag(node)) {
                .identifier => {
                    const ident = @intFromEnum(node);
                    if (self.file.paramOf(ident)) |param| {
                        if (param.comptime_noalias) |token| if (tree.tokenTag(token) == .keyword_comptime) return false;
                        const decl = self.file.declOf(ident) orelse return false;
                        var buffer: [1]Ast.Node.Index = undefined;
                        const proto = tree.fullFnProto(&buffer, @enumFromInt(decl.node)) orelse return false;
                        if (proto.extern_export_inline_token) |token| if (tree.tokenTag(token) == .keyword_inline) return false;
                        // `anytype` and `type` can stand for a value that is known at compile time.
                        const type_expr = param.type_expr orelse return false;
                        return !std.mem.eql(u8, tree.getNodeSource(type_expr), "type");
                    }
                    const decl = self.file.varDeclOf(ident) orelse return false;
                    if (decl.comptime_token != null) return false;
                    if (!self.file.isConst(decl)) return true;
                    return self.isRuntimeValue(decl.ast.init_node.unwrap() orelse return false, depth - 1);
                },
                .grouped_expression, .unwrap_optional => return self.isRuntimeValue(tree.nodeData(node).node_and_token[0], depth - 1),
                .field_access => {
                    const base, const name_token = tree.nodeData(node).node_and_token;
                    // The length of an array is a part of its type.
                    if (std.mem.eql(u8, tree.tokenSlice(name_token), "len")) {
                        const base_type = self.file.expr(@intFromEnum(base)).declaredType() orelse return false;
                        if (base_type.sliceSentinel() == null) return false;
                    }
                    return self.isRuntimeValue(base, depth - 1);
                },
                .bool_not, .deref, .@"try" => return self.isRuntimeValue(tree.nodeData(node).node, depth - 1),
                .array_access => return self.isRuntimeValue(tree.nodeData(node).node_and_node[0], depth - 1),
                .equal_equal, .bang_equal, .less_than, .greater_than, .less_or_equal, .greater_or_equal => {
                    const lhs, const rhs = tree.nodeData(node).node_and_node;
                    return self.isRuntimeValue(lhs, depth - 1) or self.isRuntimeValue(rhs, depth - 1);
                },
                // One side that is known at compile time can decide the result.
                .bool_and, .bool_or => {
                    const lhs, const rhs = tree.nodeData(node).node_and_node;
                    return self.isRuntimeValue(lhs, depth - 1) and self.isRuntimeValue(rhs, depth - 1);
                },
                else => return false,
            }
        }

        fn enclosing(self: *const Flow, node: u32, tag: Ast.Node.Tag) ?u32 {
            var current = self.parents[node];
            while (current != 0) : (current = self.parents[current]) {
                const current_tag = self.file.tree.nodeTag(@enumFromInt(current));
                if (current_tag == tag) return current;
                if (current_tag == .fn_decl) return null;
            }
            return null;
        }

        // The allocation.

        /// Whether the call allocates with a sentinel from a `std.mem.Allocator` that can free
        /// single allocations. An arena frees all its memory at once, whatever the slices are.
        fn usesKnownAllocator(self: *const Flow, node: u32, kind: SentinelCallKind) bool {
            const tree = self.file.tree;
            var buffer: [1]Ast.Node.Index = undefined;
            const call = tree.fullCall(&buffer, @enumFromInt(node)) orelse return false;
            const params = call.ast.params;
            const receiver = tree.nodeData(call.ast.fn_expr).node_and_token[0];

            const sentinel_index: ?usize = switch (kind) {
                .read_to_end_alloc_options => 4,
                .alloc_with_options => 3,
                .alloc_sentinel, .dupe_z, .alloc_print_sentinel => null,
            };
            if (sentinel_index) |index| {
                if (index >= params.len or !self.isLiteralValue(params[index])) return false;
            }

            if (self.isFreeingAllocator(receiver)) return true;
            // The allocator is the first argument of the other functions of `std`.
            const is_std_function = switch (kind) {
                .alloc_print_sentinel => self.file.expr(@intFromEnum(call.ast.fn_expr)).isStdPath(&.{ "fmt", "allocPrintSentinel" }),
                // A method of a file. Zwanzig finds the function when the project declares it.
                .read_to_end_alloc_options => self.file.expr(node).callee() == null,
                .alloc_with_options, .alloc_sentinel, .dupe_z => false,
            };
            return is_std_function and params.len > 0 and self.isFreeingAllocator(params[0]);
        }

        /// True for a number or a character, or a constant that is one: never null.
        fn isLiteralValue(self: *const Flow, node: Ast.Node.Index) bool {
            const tree = self.file.tree;
            const value = if (tree.nodeTag(node) == .identifier) blk: {
                const decl = self.file.varDeclOf(@intFromEnum(node)) orelse return false;
                if (!self.file.isConst(decl)) return false;
                break :blk decl.ast.init_node.unwrap() orelse return false;
            } else node;
            return switch (tree.nodeTag(value)) {
                .number_literal, .char_literal => true,
                else => false,
            };
        }

        /// True for an allocator of `std` that frees single allocations, and for a parameter or
        /// a field of the type `std.mem.Allocator` without `arena` in its name or path. What
        /// such a value really is, the type does not tell.
        fn isFreeingAllocator(self: *const Flow, node: Ast.Node.Index) bool {
            return self.isFreeingAllocatorAt(node, types.max_depth);
        }

        fn isFreeingAllocatorAt(self: *const Flow, node: Ast.Node.Index, depth: u32) bool {
            if (depth == 0) return false;
            const expr = self.file.expr(@intFromEnum(node));
            const std_allocators = [_][]const []const u8{
                &.{ "testing", "allocator" },
                &.{ "heap", "page_allocator" },
                &.{ "heap", "c_allocator" },
                &.{ "heap", "raw_c_allocator" },
                &.{ "heap", "smp_allocator" },
                &.{ "heap", "wasm_allocator" },
            };
            for (std_allocators) |path| {
                if (expr.isStdPath(path)) return true;
            }
            const source = self.file.tree.getNodeSource(node);
            for (0..source.len) |start| {
                if (std.ascii.startsWithIgnoreCase(source[start..], "arena")) return false;
            }
            // The value of a variable says more than its type.
            if (self.file.varDeclOf(@intFromEnum(node))) |decl| {
                if (!self.file.isConst(decl)) return false;
                return self.isFreeingAllocatorAt(decl.ast.init_node.unwrap() orelse return false, depth - 1);
            }
            switch (expr.tag()) {
                .identifier, .field_access => {},
                else => return false,
            }
            return (expr.declaredType() orelse return false).isStdAllocator();
        }

        /// Whether a slice without the sentinel receives the memory of the call, and nothing
        /// keeps or restores the sentinel.
        fn losesSentinel(self: *Flow, call_node: u32) std.mem.Allocator.Error!bool {
            self.holders.clearRetainingCapacity();
            var seen: std.EnumSet(Fate) = .empty;
            seen.insert(try self.fateOf(call_node, .fresh));
            if (self.holders.count() > 0) {
                // A value that comes from the call goes to one local at most.
                const first = self.holders.keys()[0];
                const fates = self.holder_fates.get(first) orelse try self.fatesOfHolders();
                try self.holder_fates.put(self.allocator, first, fates);
                seen.setUnion(fates);
            }

            if (seen.contains(.unknown)) return false;
            // A function can free the value on one path and return it on another.
            if (seen.contains(.returned)) return true;
            return !seen.contains(.foreign) and !seen.contains(.freed) and (seen.contains(.lost) or seen.contains(.stored));
        }

        /// What happens to the values of `holders`, and of the locals that they are copied to.
        fn fatesOfHolders(self: *Flow) std.mem.Allocator.Error!std.EnumSet(Fate) {
            var fates: std.EnumSet(Fate) = .empty;
            var index: usize = 0;
            while (index < self.holders.count()) : (index += 1) {
                const holder = self.holders.keys()[index];
                for (self.usesOf(holder.decl)) |use| {
                    const fate = try self.fateOf(use, holder.mode);
                    // Nothing that happens to a part changes who owns the whole.
                    if (holder.mode == .part and fate != .returned) continue;
                    fates.insert(fate);
                }
            }
            return fates;
        }

        // The uses.

        /// What happens to the value of `start`. A local that receives it is added to
        /// `holders`, and its own uses decide.
        fn fateOf(self: *Flow, start: u32, start_mode: Mode) std.mem.Allocator.Error!Fate {
            const tree = self.file.tree;
            var current = start;
            var mode = start_mode;
            // Another value can take the place of this one.
            var is_merged = false;
            while (true) {
                const parent = self.parents[current];
                if (parent == 0) return .unknown;
                const node: Ast.Node.Index = @enumFromInt(parent);
                switch (tree.nodeTag(node)) {
                    .grouped_expression, .@"try" => {},
                    .@"catch", .@"orelse", .@"if", .if_simple => {
                        if (tree.fullIf(node)) |full| {
                            if (@intFromEnum(full.ast.cond_expr) == current) return .unknown;
                            is_merged = true;
                        } else if (!control_flow.neverYieldsValue(tree, @intFromEnum(tree.nodeData(node).node_and_node[1]))) {
                            is_merged = true;
                        }
                        if (try self.isPlainValue(parent)) mode = mode.withoutSentinel();
                    },
                    .switch_case_one, .switch_case_inline_one, .switch_case, .switch_case_inline => {
                        const case = tree.fullSwitchCase(node) orelse return .unknown;
                        if (@intFromEnum(case.ast.target_expr) != current) return .unknown;
                        const switch_node = self.parents[parent];
                        if (switch_node == 0) return .unknown;
                        is_merged = true;
                        if (try self.isPlainValue(switch_node)) mode = mode.withoutSentinel();
                        current = switch_node;
                        continue;
                    },
                    .@"break" => {
                        const label_token = tree.nodeData(node).opt_token_and_opt_node[0].unwrap() orelse return .unknown;
                        const label = tree.tokenSlice(label_token);
                        var target = self.parents[parent];
                        while (target != 0 and !self.hasLabel(target, label)) target = self.parents[target];
                        const breaks = self.breaks.get(target) orelse return .unknown;
                        if (breaks.values.items.len > 1) is_merged = true;
                        if (try self.isPlainValue(target)) mode = mode.withoutSentinel();
                        current = target;
                        continue;
                    },
                    .slice_open, .slice => {
                        const full = tree.fullSlice(node) orelse return .unknown;
                        if (@intFromEnum(full.ast.sliced) != current) return .borrowed;
                        // `s[0..]` is `s`.
                        const is_whole = tree.nodeTag(node) == .slice_open and
                            std.mem.eql(u8, tree.getNodeSource(full.ast.start), "0");
                        if (!is_whole) {
                            if (mode.isFresh()) return .unknown;
                            mode = .part;
                        }
                    },
                    .simple_var_decl, .local_var_decl, .global_var_decl, .aligned_var_decl => {
                        return self.localFate(node, current, mode, is_merged);
                    },
                    .assign => return self.assignmentFate(node, current, mode, is_merged),
                    .@"return" => {
                        // The type of the value is known, whatever the return type is.
                        if (mode == .fresh_plain) return .lost;
                        return typeFate(self.returnType(parent), mode, .returned);
                    },
                    .call, .call_comma, .call_one, .call_one_comma => return self.callFate(parent, current, mode),
                    .builtin_call, .builtin_call_comma, .builtin_call_two, .builtin_call_two_comma => {
                        const name = type_exprs.builtinCallName(tree, parent) orelse return .unknown;
                        if (std.mem.eql(u8, name, "@as")) {
                            const sentinel = (self.slotType(current) orelse return .unknown).sliceSentinel() orelse return .unknown;
                            if (!sentinel) mode = mode.withoutSentinel();
                        } else if (std.mem.eql(u8, name, "@unionInit")) {
                            return self.memberFate(current, mode);
                        } else {
                            for ([_][]const u8{ "@memcpy", "@memset", "@memmove", "@TypeOf" }) |reading| {
                                if (std.mem.eql(u8, name, reading)) return .borrowed;
                            }
                            return .unknown;
                        }
                    },
                    .field_access => {
                        if (self.isLengthRead(parent)) return .borrowed;
                        return if (self.isExternArgument(parent)) .foreign else .unknown;
                    },
                    .array_access, .equal_equal, .bang_equal, .for_simple, .@"for" => return .borrowed,
                    .struct_init,
                    .struct_init_comma,
                    .struct_init_one,
                    .struct_init_one_comma,
                    .struct_init_dot,
                    .struct_init_dot_comma,
                    .struct_init_dot_two,
                    .struct_init_dot_two_comma,
                    .array_init,
                    .array_init_comma,
                    .array_init_one,
                    .array_init_one_comma,
                    .array_init_dot,
                    .array_init_dot_comma,
                    .array_init_dot_two,
                    .array_init_dot_two_comma,
                    => return self.memberFate(current, mode),
                    else => return .unknown,
                }
                current = parent;
            }
        }

        /// The fate of a value that goes into a place of type `slot`. A value that nothing else
        /// holds is lost there at once.
        fn typeFate(slot: ?types.Expr, mode: Mode, fate: Fate) Fate {
            const sentinel = (slot orelse return .unknown).sliceSentinel() orelse return .unknown;
            if (sentinel) return .unknown;
            return if (mode.isFresh()) .lost else fate;
        }

        fn localFate(self: *Flow, node: Ast.Node.Index, value: u32, mode: Mode, is_merged: bool) std.mem.Allocator.Error!Fate {
            const full = self.file.tree.fullVarDecl(node) orelse return .unknown;
            if (full.ast.init_node.unwrap() != @as(Ast.Node.Index, @enumFromInt(value))) return .unknown;
            const id = self.decls.get(full.ast.mut_token + 1) orelse return .unknown;
            if (self.file.bindings.decl(id).kind != .local_var) return .unknown;
            // The other value may be what a later use of the local frees.
            if (is_merged and !mode.isFresh()) return .unknown;

            const slot_mode = if (full.ast.type_node.unwrap()) |type_node| blk: {
                const sentinel = self.file.expr(@intFromEnum(type_node)).sliceSentinel() orelse return .unknown;
                if (sentinel) return .unknown;
                break :blk mode.withoutSentinel();
            } else mode;
            switch (slot_mode) {
                .fresh, .sentinel => try self.holders.put(self.allocator, .{ .decl = id, .mode = .sentinel }, {}),
                .part => try self.holders.put(self.allocator, .{ .decl = id, .mode = .part }, {}),
                .fresh_plain, .plain => return self.addPlainHolder(id, slot_mode, null),
            }
            return .borrowed;
        }

        /// Follows a local without the sentinel, when it holds this value and no other. With
        /// `assignment`, the local gets the value there, else in its declaration.
        fn addPlainHolder(self: *Flow, id: DeclId, mode: Mode, assignment: ?Ast.Node.Index) std.mem.Allocator.Error!Fate {
            const tree = self.file.tree;
            const start = if (assignment) |node| tree.lastToken(node) else 0;
            for (self.usesOf(id)) |use| {
                const parent: Ast.Node.Index = @enumFromInt(self.parents[use]);
                const is_target = tree.nodeTag(parent) == .assign and @intFromEnum(tree.nodeData(parent).node_and_node[0]) == use;
                if (is_target) {
                    if (parent != assignment) return .unknown;
                } else if (tree.nodeMainToken(@enumFromInt(use)) < start) return .unknown;
            }
            try self.holders.put(self.allocator, .{ .decl = id, .mode = if (mode == .part) .part else .plain }, {});
            return if (mode.isFresh()) .lost else .borrowed;
        }

        fn assignmentFate(self: *Flow, node: Ast.Node.Index, value: u32, mode: Mode, is_merged: bool) std.mem.Allocator.Error!Fate {
            const tree = self.file.tree;
            const target, const assigned = tree.nodeData(node).node_and_node;
            // `addPlainHolder` follows a local only when this is the one that gives it the value.
            if (@intFromEnum(target) == value and mode == .plain) return .borrowed;
            if (@intFromEnum(assigned) != value) return .unknown;
            const target_node = @intFromEnum(target);
            if (tree.nodeTag(target) == .identifier) {
                if (std.mem.eql(u8, tree.tokenSlice(tree.nodeMainToken(target)), "_")) return .borrowed;
                const fate = typeFate(self.file.expr(target_node).declaredType(), mode, .stored);
                if (fate == .unknown) return fate;
                const id = self.file.bindings.resolve(target_node) orelse return .unknown;
                if (self.file.bindings.decl(id).kind != .local_var) return fate;
                if (is_merged and !mode.isFresh()) return .unknown;
                return self.addPlainHolder(id, mode.withoutSentinel(), node);
            }
            return typeFate(self.file.expr(target_node).declaredType(), mode, .stored);
        }

        /// The fate of a value inside a struct, union or array literal: of the slot it goes
        /// into, and of the literal.
        fn memberFate(self: *Flow, value: u32, mode: Mode) Fate {
            const fate = typeFate(self.slotType(value), mode, .stored);
            const tree = self.file.tree;
            var current = self.parents[value];
            while (true) {
                const parent = self.parents[current];
                if (parent == 0) return .unknown;
                const node: Ast.Node.Index = @enumFromInt(parent);
                var buffer: [2]Ast.Node.Index = undefined;
                if (tree.fullStructInit(&buffer, node) == null and tree.fullArrayInit(&buffer, node) == null) {
                    switch (tree.nodeTag(node)) {
                        .grouped_expression, .address_of, .@"try" => {},
                        .@"return" => return if (fate == .stored) .returned else fate,
                        .simple_var_decl, .local_var_decl, .global_var_decl, .aligned_var_decl, .assign => return fate,
                        .call, .call_comma, .call_one, .call_one_comma => {
                            if (self.keptArgumentType(parent, current) != null) return fate;
                            if (fate == .lost) return fate;
                            // The arguments of `std.debug.print("{s}", .{s})`.
                            return if (self.isReadingStdCall(parent)) .borrowed else .unknown;
                        },
                        else => return if (fate == .lost) fate else .unknown,
                    }
                }
                current = parent;
            }
        }

        fn callFate(self: *Flow, call_node: u32, argument: u32, mode: Mode) std.mem.Allocator.Error!Fate {
            const tree = self.file.tree;
            var buffer: [1]Ast.Node.Index = undefined;
            const call = tree.fullCall(&buffer, @enumFromInt(call_node)) orelse return .unknown;
            if (@intFromEnum(call.ast.fn_expr) == argument) return .unknown;

            if (methodName(tree, call.ast.fn_expr)) |method| {
                if (std.mem.eql(u8, method, "free")) {
                    const receiver = tree.nodeData(call.ast.fn_expr).node_and_token[0];
                    if (!self.isFreeingAllocator(receiver)) return .unknown;
                    return switch (mode) {
                        .plain, .fresh_plain => .lost,
                        // After an error the value goes nowhere else.
                        .sentinel => if (self.enclosing(call_node, .@"errdefer") != null) .borrowed else .freed,
                        .fresh, .part => .unknown,
                    };
                }
            }
            if (self.keptArgumentType(call_node, argument)) |element_type| return typeFate(element_type, mode, .stored);
            if (self.isReadingStdCall(call_node)) return .borrowed;
            if (self.isExternArgument(argument)) return if (mode.isFresh()) .unknown else .foreign;

            const parameter = self.parameterOf(call_node, argument) orelse return .unknown;
            const fate = try self.parameterFate(parameter.decl);
            if (fate == .lost and parameter.has_sentinel) return .freed;
            return fate;
        }

        /// Functions of `std` that only read a slice, and do not give it back.
        const reading_std_functions = [_][]const []const u8{
            &.{ "debug", "print" },
            &.{ "log", "err" },
            &.{ "log", "warn" },
            &.{ "log", "info" },
            &.{ "log", "debug" },
            &.{ "mem", "eql" },
            &.{ "mem", "startsWith" },
            &.{ "mem", "endsWith" },
            &.{ "mem", "indexOf" },
            &.{ "mem", "indexOfScalar" },
            &.{ "testing", "expectEqualStrings" },
            &.{ "testing", "expectEqualSlices" },
        };

        fn isReadingStdCall(self: *const Flow, call_node: u32) bool {
            var buffer: [1]Ast.Node.Index = undefined;
            const call = self.file.tree.fullCall(&buffer, @enumFromInt(call_node)) orelse return false;
            const callee = self.file.expr(@intFromEnum(call.ast.fn_expr));
            for (reading_std_functions) |path| {
                if (callee.isStdPath(path)) return true;
            }
            return false;
        }

        /// True for an argument of an `extern fn`: a slice, or its `ptr`.
        fn isExternArgument(self: *const Flow, argument: u32) bool {
            const tree = self.file.tree;
            if (tree.nodeTag(@enumFromInt(argument)) == .field_access) {
                const name_token = tree.nodeData(@enumFromInt(argument)).node_and_token[1];
                if (!std.mem.eql(u8, tree.tokenSlice(name_token), "ptr")) return false;
            }
            var buffer: [1]Ast.Node.Index = undefined;
            const parent = self.parents[argument];
            const call = tree.fullCall(&buffer, @enumFromInt(parent)) orelse return false;
            if (@intFromEnum(call.ast.fn_expr) == argument) return false;
            const callee = self.file.expr(parent).callee() orelse return false;
            const proto = callee.function.file.tree.fullFnProto(&buffer, @enumFromInt(callee.function.node)) orelse return false;
            return callee.function.file.tree.tokenTag(proto.extern_export_inline_token orelse return false) == .keyword_extern;
        }

        /// True for a read of `s.len`. A new length changes what a later `free` frees.
        fn isLengthRead(self: *const Flow, field_access: u32) bool {
            const tree = self.file.tree;
            const node: Ast.Node.Index = @enumFromInt(field_access);
            if (!std.mem.eql(u8, tree.tokenSlice(tree.nodeData(node).node_and_token[1]), "len")) return false;
            const parent: Ast.Node.Index = @enumFromInt(self.parents[field_access]);
            return switch (tree.nodeTag(parent)) {
                .address_of, .assign_destructure => false,
                .assign => tree.nodeData(parent).node_and_node[0] != node,
                .assign_add,
                .assign_add_wrap,
                .assign_add_sat,
                .assign_sub,
                .assign_sub_wrap,
                .assign_sub_sat,
                .assign_mul,
                .assign_mul_wrap,
                .assign_mul_sat,
                .assign_div,
                .assign_mod,
                .assign_shl,
                .assign_shl_sat,
                .assign_shr,
                .assign_bit_and,
                .assign_bit_or,
                .assign_bit_xor,
                => tree.nodeData(parent).node_and_node[0] != node,
                else => true,
            };
        }

        const Parameter = struct { decl: DeclId, has_sentinel: bool };

        /// The slice parameter that an argument goes into, when this file has the function.
        fn parameterOf(self: *const Flow, call_node: u32, argument: u32) ?Parameter {
            const tree = self.file.tree;
            const call = self.file.expr(call_node);
            const callee = call.callee() orelse return null;
            if (callee.function.file != self.file or tree.nodeTag(@enumFromInt(callee.function.node)) != .fn_decl) return null;
            var buffer: [1]Ast.Node.Index = undefined;
            const proto = tree.fullFnProto(&buffer, @enumFromInt(callee.function.node)) orelse return null;
            var params = proto.iterate(tree);
            var index: u32 = 0;
            while (params.next()) |param| : (index += 1) {
                const passed = callee.argument(call, index) orelse continue;
                if (passed.node != argument) continue;
                return .{
                    .decl = self.decls.get(param.name_token orelse return null) orelse return null,
                    .has_sentinel = self.file.expr(@intFromEnum(param.type_expr orelse return null)).sliceSentinel() orelse return null,
                };
            }
            return null;
        }

        /// What a function does with a slice that it gets: `lost` when it always frees it,
        /// `borrowed` when it only reads it, else `unknown`. Only the uses of the parameter
        /// itself count, so the answer does not lead to another function.
        fn parameterFate(self: *Flow, parameter: DeclId) std.mem.Allocator.Error!Fate {
            const known = try self.parameters.getOrPut(self.allocator, parameter);
            if (known.found_existing) return known.value_ptr.*;

            var fate: Fate = .borrowed;
            for (self.usesOf(parameter)) |use| {
                if (self.isAlwaysFreed(use)) {
                    if (fate == .borrowed) fate = .lost;
                } else if (!self.isRead(use)) fate = .unknown;
            }
            known.value_ptr.* = fate;
            return fate;
        }

        /// True for `free(parameter)` that every call of the function reaches: a statement of
        /// its body, also with `defer`, and nothing before it can leave the function.
        fn isAlwaysFreed(self: *const Flow, use: u32) bool {
            const tree = self.file.tree;
            const free_call = self.parents[use];
            var buffer: [1]Ast.Node.Index = undefined;
            const call = tree.fullCall(&buffer, @enumFromInt(free_call)) orelse return false;
            const method = methodName(tree, call.ast.fn_expr) orelse return false;
            if (!std.mem.eql(u8, method, "free") or @intFromEnum(call.ast.fn_expr) == use) return false;
            if (!self.isFreeingAllocator(tree.nodeData(call.ast.fn_expr).node_and_token[0])) return false;

            var statement = free_call;
            if (tree.nodeTag(@enumFromInt(self.parents[statement])) == .@"defer") statement = self.parents[statement];
            const body = self.parents[statement];
            if (!ast_walk.isBlockTag(tree.nodeTag(@enumFromInt(body)))) return false;
            if (tree.nodeTag(@enumFromInt(self.parents[body])) != .fn_decl) return false;
            for (tree.firstToken(@enumFromInt(body))..tree.firstToken(@enumFromInt(statement))) |token| {
                switch (tree.tokenTag(@intCast(token))) {
                    .keyword_return, .keyword_try, .keyword_unreachable => return false,
                    else => {},
                }
            }
            return true;
        }

        fn isRead(self: *const Flow, use: u32) bool {
            const tree = self.file.tree;
            const parent: Ast.Node.Index = @enumFromInt(self.parents[use]);
            var buffer: [2]Ast.Node.Index = undefined;
            return switch (tree.nodeTag(parent)) {
                .array_access, .for_simple, .@"for" => true,
                .field_access => self.isLengthRead(@intFromEnum(parent)),
                .assign => blk: {
                    const target = tree.nodeData(parent).node_and_node[0];
                    break :blk tree.nodeTag(target) == .identifier and std.mem.eql(u8, tree.tokenSlice(tree.nodeMainToken(target)), "_");
                },
                .call, .call_comma, .call_one, .call_one_comma => self.isReadingStdCall(@intFromEnum(parent)),
                else => tree.fullArrayInit(&buffer, parent) != null and self.isReadingStdCall(self.parents[@intFromEnum(parent)]),
            };
        }

        // The types.

        /// The type of the place that the context of `node` gives it, or null when there is
        /// none or the rule does not know it.
        fn slotType(self: *const Flow, node: u32) ?types.Expr {
            const tree = self.file.tree;
            const parent = self.parents[node];
            if (parent == 0) return null;
            const parent_node: Ast.Node.Index = @enumFromInt(parent);
            const child: Ast.Node.Index = @enumFromInt(node);
            var buffer: [2]Ast.Node.Index = undefined;

            if (tree.fullStructInit(&buffer, parent_node)) |struct_init| {
                const name_token = types.structInitFieldNameToken(tree, node) orelse return null;
                const init_type = if (struct_init.ast.type_expr.unwrap()) |type_expr|
                    self.file.expr(@intFromEnum(type_expr))
                else
                    self.slotType(parent) orelse return null;
                const container = init_type.payloadType().container() orelse return null;
                return container.fieldType(types.identifierName(tree, name_token) orelse return null);
            }
            if (tree.fullArrayInit(&buffer, parent_node)) |array_init| {
                const init_type = if (array_init.ast.type_expr.unwrap()) |type_expr|
                    self.file.expr(@intFromEnum(type_expr))
                else
                    self.slotType(parent) orelse return null;
                return init_type.payloadType().elementType();
            }

            switch (tree.nodeTag(parent_node)) {
                .grouped_expression => return self.slotType(parent),
                // `const names: []const []const u8 = &.{s};`
                .address_of => return if (tree.fullArrayInit(&buffer, child) == null) null else self.slotType(parent),
                .assign => {
                    const target, const value = tree.nodeData(parent_node).node_and_node;
                    return if (value == child) self.file.expr(@intFromEnum(target)).declaredType() else null;
                },
                .@"return" => return self.returnType(parent),
                .simple_var_decl, .local_var_decl, .global_var_decl, .aligned_var_decl => {
                    const full = tree.fullVarDecl(parent_node) orelse return null;
                    return self.file.expr(@intFromEnum(full.ast.type_node.unwrap() orelse return null));
                },
                .call, .call_comma, .call_one, .call_one_comma => return self.keptArgumentType(parent, node),
                .builtin_call, .builtin_call_comma, .builtin_call_two, .builtin_call_two_comma => {
                    const name = type_exprs.builtinCallName(tree, parent) orelse return null;
                    const params = tree.builtinCallParams(&buffer, parent_node) orelse return null;
                    if (std.mem.eql(u8, name, "@as") and params.len == 2 and params[1] == child) {
                        return self.file.expr(@intFromEnum(params[0]));
                    }
                    if (std.mem.eql(u8, name, "@unionInit") and params.len == 3 and params[2] == child) {
                        if (tree.nodeTag(params[1]) != .string_literal) return null;
                        const quoted = tree.tokenSlice(tree.nodeMainToken(params[1]));
                        const container = self.file.expr(@intFromEnum(params[0])).container() orelse return null;
                        return container.fieldType(quoted[1 .. quoted.len - 1]);
                    }
                    return null;
                },
                else => return null,
            }
        }

        fn returnType(self: *const Flow, node: u32) ?types.Expr {
            const tree = self.file.tree;
            var buffer: [1]Ast.Node.Index = undefined;
            const proto = tree.fullFnProto(&buffer, @enumFromInt(self.enclosing(node, .fn_decl) orelse return null)) orelse return null;
            return self.file.expr(@intFromEnum(proto.ast.return_type.unwrap() orelse return null));
        }

        /// The type that a container of `std` keeps its last argument in: `T` for
        /// `list.append(gpa, value)` with `list: std.ArrayList(T)`. Null for every other call
        /// and argument.
        fn keptArgumentType(self: *const Flow, call_node: u32, argument: u32) ?types.Expr {
            const tree = self.file.tree;
            var buffer: [1]Ast.Node.Index = undefined;
            const call = tree.fullCall(&buffer, @enumFromInt(call_node)) orelse return null;
            const method = methodName(tree, call.ast.fn_expr) orelse return null;
            const keeps_element = contains(&element_methods, method);
            if (!keeps_element and !contains(&entry_methods, method)) return null;
            if (call.ast.params.len == 0 or @intFromEnum(call.ast.params[call.ast.params.len - 1]) != argument) return null;

            const receiver = self.file.expr(@intFromEnum(tree.nodeData(call.ast.fn_expr).node_and_token[0]));
            const container_type = (receiver.declaredType() orelse return null).pointeeOrSelf();
            const instance = container_type.genericCall() orelse return null;
            var type_buffer: [1]Ast.Node.Index = undefined;
            const generic = instance.file.tree.fullCall(&type_buffer, @enumFromInt(instance.node)) orelse return null;
            if (!instance.at(generic.ast.fn_expr).isFromOutside() or generic.ast.params.len == 0) return null;
            // `StringHashMap(V)` has only the type of the value, the other maps have the key first.
            const index: usize = if (keeps_element or generic.ast.params.len == 1) 0 else 1;
            return instance.at(generic.ast.params[index]);
        }

        fn contains(names: []const []const u8, name: []const u8) bool {
            for (names) |candidate| {
                if (std.mem.eql(u8, candidate, name)) return true;
            }
            return false;
        }

        /// Whether the value is certainly a slice without a sentinel, for an expression that
        /// can have the values of several others: one of them is such a slice, and all of them
        /// take part in its type, so the others are coerced to it.
        fn isPlainValue(self: *Flow, node: u32) std.mem.Allocator.Error!bool {
            if (self.plain_values.get(node)) |known| return known;
            const is_plain = try self.computePlainValue(@enumFromInt(node));
            try self.plain_values.put(self.allocator, node, is_plain);
            return is_plain;
        }

        fn computePlainValue(self: *Flow, node: Ast.Node.Index) std.mem.Allocator.Error!bool {
            const tree = self.file.tree;
            const index = @intFromEnum(node);
            switch (tree.nodeTag(node)) {
                .grouped_expression => return self.isPlainValue(@intFromEnum(tree.nodeData(node).node_and_token[0])),
                .@"try" => return self.isPlainValue(@intFromEnum(tree.nodeData(node).node)),
                .@"catch", .@"orelse" => |tag| {
                    const operand, const other = tree.nodeData(node).node_and_node;
                    if (tag == .@"orelse" and !self.isRuntimeValue(operand, types.max_depth)) return false;
                    return try self.isPlainValue(@intFromEnum(operand)) or try self.isPlainValue(@intFromEnum(other));
                },
                .@"if", .if_simple => {
                    const full = tree.fullIf(node) orelse return false;
                    const else_expr = full.ast.else_expr.unwrap() orelse return false;
                    if (self.mayBeComptimeChoice(index)) return false;
                    return try self.isPlainValue(@intFromEnum(full.ast.then_expr)) or try self.isPlainValue(@intFromEnum(else_expr));
                },
                .@"switch", .switch_comma => {
                    if (self.mayBeComptimeChoice(index)) return false;
                    for (tree.switchFull(node).ast.cases) |case_node| {
                        const case = tree.fullSwitchCase(case_node) orelse continue;
                        if (try self.isPlainValue(@intFromEnum(case.ast.target_expr))) return true;
                    }
                    return false;
                },
                .block, .block_semicolon, .block_two, .block_two_semicolon => {
                    const breaks = self.breaks.get(index) orelse return false;
                    if (breaks.may_be_comptime_choice) return false;
                    for (breaks.values.items) |value| {
                        if (try self.isPlainValue(value)) return true;
                    }
                    return false;
                },
                else => {},
            }
            var buffer: [1]Ast.Node.Index = undefined;
            if (tree.fullCall(&buffer, node)) |call| {
                if (methodName(tree, call.ast.fn_expr)) |method| {
                    if (contains(&.{ "alloc", "dupe" }, method)) {
                        const receiver = self.file.expr(@intFromEnum(tree.nodeData(call.ast.fn_expr).node_and_token[0]));
                        if ((receiver.declaredType() orelse receiver).isStdAllocator()) return true;
                    }
                }
            }
            const declared = self.file.expr(index).declaredType() orelse return false;
            return !(declared.sliceSentinel() orelse return false);
        }
    };
};

test "sentinel_alloc detects readToEndAllocOptions with non-null sentinel" {
    const testing = std.testing;
    const alloc = testing.allocator;

    const code: [:0]const u8 =
        \\const std = @import("std");
        \\fn foo() void {
        \\    const file = std.fs.cwd().openFile("test.txt", .{}) catch return;
        \\    defer file.close();
        \\    const content: []u8 = file.readToEndAllocOptions(
        \\        std.heap.page_allocator,
        \\        1024,
        \\        null,
        \\        @alignOf(u8),
        \\        0,
        \\    ) catch return;
        \\    _ = content;
        \\}
    ;

    var source = Source.init(alloc, "test.zig", code);
    defer source.deinit();

    var diagnostics: std.ArrayList(Diagnostic) = .empty;
    defer {
        for (diagnostics.items) |*diag| {
            diag.deinit(alloc);
        }
        diagnostics.deinit(alloc);
    }

    try SentinelAllocRule.rule.checkFn(&source, alloc, &diagnostics);
    try testing.expectEqual(@as(usize, 1), diagnostics.items.len);
    try testing.expectEqualStrings("sentinel-alloc", diagnostics.items[0].rule_id);
}

test "sentinel_alloc ignores null sentinel" {
    const testing = std.testing;
    const alloc = testing.allocator;

    const code: [:0]const u8 =
        \\const std = @import("std");
        \\fn foo() void {
        \\    const file = std.fs.cwd().openFile("test.txt", .{}) catch return;
        \\    defer file.close();
        \\    const content = file.readToEndAllocOptions(
        \\        std.heap.page_allocator,
        \\        1024,
        \\        null,
        \\        @alignOf(u8),
        \\        null,
        \\    ) catch return;
        \\    _ = content;
        \\}
    ;

    var source = Source.init(alloc, "test.zig", code);
    defer source.deinit();

    var diagnostics: std.ArrayList(Diagnostic) = .empty;
    defer {
        for (diagnostics.items) |*diag| {
            diag.deinit(alloc);
        }
        diagnostics.deinit(alloc);
    }

    try SentinelAllocRule.rule.checkFn(&source, alloc, &diagnostics);
    try testing.expectEqual(@as(usize, 0), diagnostics.items.len);
}

test "sentinel_alloc detects dupeZ stored as non-sentinel" {
    const testing = std.testing;
    const alloc = testing.allocator;

    const code: [:0]const u8 =
        \\const std = @import("std");
        \\fn foo(allocator: std.mem.Allocator) void {
        \\    const s: []u8 = allocator.dupeZ(u8, "hello") catch return;
        \\    _ = s;
        \\}
    ;

    var source = Source.init(alloc, "test.zig", code);
    defer source.deinit();

    var diagnostics: std.ArrayList(Diagnostic) = .empty;
    defer {
        for (diagnostics.items) |*diag| {
            diag.deinit(alloc);
        }
        diagnostics.deinit(alloc);
    }

    try SentinelAllocRule.rule.checkFn(&source, alloc, &diagnostics);
    try testing.expectEqual(@as(usize, 1), diagnostics.items.len);
    try testing.expect(std.mem.indexOf(u8, diagnostics.items[0].message, "dupeZ") != null);
}

test "sentinel_alloc ignores dupeZ stored as sentinel" {
    const testing = std.testing;
    const alloc = testing.allocator;

    const code: [:0]const u8 =
        \\const std = @import("std");
        \\fn foo(allocator: std.mem.Allocator) void {
        \\    const s: [:0]u8 = allocator.dupeZ(u8, "hello") catch return;
        \\    _ = s;
        \\}
    ;

    var source = Source.init(alloc, "test.zig", code);
    defer source.deinit();

    var diagnostics: std.ArrayList(Diagnostic) = .empty;
    defer {
        for (diagnostics.items) |*diag| {
            diag.deinit(alloc);
        }
        diagnostics.deinit(alloc);
    }

    try SentinelAllocRule.rule.checkFn(&source, alloc, &diagnostics);
    try testing.expectEqual(@as(usize, 0), diagnostics.items.len);
}

test "sentinel_alloc detects allocSentinel stored as non-sentinel" {
    const testing = std.testing;
    const alloc = testing.allocator;

    const code: [:0]const u8 =
        \\const std = @import("std");
        \\fn foo(allocator: std.mem.Allocator) void {
        \\    const s: []u8 = allocator.allocSentinel(u8, 10, 0) catch return;
        \\    _ = s;
        \\}
    ;

    var source = Source.init(alloc, "test.zig", code);
    defer source.deinit();

    var diagnostics: std.ArrayList(Diagnostic) = .empty;
    defer {
        for (diagnostics.items) |*diag| {
            diag.deinit(alloc);
        }
        diagnostics.deinit(alloc);
    }

    try SentinelAllocRule.rule.checkFn(&source, alloc, &diagnostics);
    try testing.expectEqual(@as(usize, 1), diagnostics.items.len);
    try testing.expect(std.mem.indexOf(u8, diagnostics.items[0].message, "allocSentinel") != null);
}
