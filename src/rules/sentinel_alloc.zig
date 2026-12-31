const std = @import("std");
const Ast = std.zig.Ast;
const Rule = @import("../rule.zig").Rule;
const Source = @import("../source.zig").Source;
const Diagnostic = @import("../diagnostic.zig").Diagnostic;
const RuleError = @import("../rule.zig").RuleError;
const ast_walk = @import("../ast_walk.zig");
const type_exprs = @import("../analysis/type_exprs.zig");
const control_flow = @import("../analysis/control_flow.zig");
const types = @import("../semantic/types.zig");
const DeclId = @import("../bindings.zig").DeclId;

/// Detects sentinel-terminated allocations that lose their sentinel.
///
/// Sentinel-terminated allocations (e.g., `[:0]u8`) allocate `len + 1` bytes but the slice
/// length is `len`. The allocator frees them correctly while the slice type keeps the
/// sentinel. A slice type without it (e.g., `[]u8`) loses the last byte, and freeing such a
/// slice is an allocation size mismatch.
///
/// These calls create sentinel-terminated allocations:
/// - `readToEndAllocOptions` with a non-null sentinel argument
/// - `allocWithOptions` with a non-null sentinel argument
/// - `allocSentinel`, `dupeZ`, `allocPrintSentinel`
///
/// The rule reports an allocation only when it sees where the sentinel is lost: a variable,
/// field, element, parameter or return type that is a slice without a sentinel, a container
/// of such slices, peer type resolution with such a slice, or `free` of a sub-slice. A
/// function that takes a `[]T` often only fills it, so a parameter counts only when the
/// function, declared in the same file, frees or stores what it gets. The rule says nothing
/// about a destination whose type it does not know.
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

        const parents = try ast_walk.buildParentMap(allocator, tree);
        defer allocator.free(parents);
        const flow: Flow = .{ .file = file, .parents = parents };

        for (0..tree.nodes.len) |i| {
            const node: u32 = @intCast(i);
            const kind = sentinelCall(tree, node) orelse continue;
            if (!flow.losesSentinel(node, false, 0)) continue;

            const message = switch (kind) {
                .read_to_end_alloc_options => "readToEndAllocOptions with non-null sentinel allocates len+1 bytes; if stored as []u8, freeing will cause size mismatch",
                .alloc_with_options => "allocWithOptions with non-null sentinel allocates len+1 bytes; if stored as []T, freeing will cause size mismatch",
                .alloc_sentinel => "allocSentinel allocates len+1 bytes; if stored as []T, freeing will cause size mismatch",
                .dupe_z => "dupeZ allocates len+1 bytes for null terminator; if stored as []T, freeing will cause size mismatch",
                .alloc_print_sentinel => "allocPrintSentinel allocates len+1 bytes; if stored as []u8, freeing will cause size mismatch",
            };

            const callee = tree.nodeData(@enumFromInt(node));
            const range = try src.nodeRangeOnLine(@enumFromInt(node), tree.nodeMainToken(callee.node_and_extra[0]));
            const diag = try Diagnostic.init(allocator, src.getFilePath(), rule.name, .warning, message, range);
            try diagnostics.append(allocator, diag);
        }
    }

    /// The kind of sentinel allocation that `node` calls, or null when it is none.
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
        const kind = for (names) |entry| {
            if (std.mem.eql(u8, method, entry[0])) break entry[1];
        } else return null;

        const sentinel_index: usize = switch (kind) {
            .read_to_end_alloc_options => 4,
            .alloc_with_options => 3,
            .alloc_sentinel, .dupe_z, .alloc_print_sentinel => return kind,
        };
        if (call.ast.params.len <= sentinel_index) return null;
        return if (isNullLiteral(tree, call.ast.params[sentinel_index])) null else kind;
    }

    fn methodName(tree: *const Ast, callee: Ast.Node.Index) ?[]const u8 {
        if (tree.nodeTag(callee) != .field_access) return null;
        return types.identifierName(tree, tree.nodeData(callee).node_and_token[1]);
    }

    fn isNullLiteral(tree: *const Ast, node: Ast.Node.Index) bool {
        if (tree.nodeTag(node) != .identifier) return false;
        return std.mem.eql(u8, tree.tokenSlice(tree.nodeMainToken(node)), "null");
    }

    /// Where the value of an allocation goes.
    const Flow = struct {
        file: *const types.File,
        parents: []const u32,
        /// The value is a parameter of a function that the allocation is passed to. Returning
        /// it hands it back to the caller, which owns it.
        in_callee: bool = false,

        /// Bounds the chain of locals and parameters that hold the value.
        const max_alias_depth = types.max_depth;

        /// Container methods that keep the slice they receive.
        const storing_methods = [_][]const u8{
            "append",
            "appendAssumeCapacity",
            "put",
            "putNoClobber",
            "putAssumeCapacity",
            "putAssumeCapacityNoClobber",
            "push",
            "prepend",
            "insert",
            "add",
        };

        /// Allocator methods whose result is a slice without a sentinel.
        const plain_allocations = [_][]const u8{ "alloc", "alignedAlloc", "dupe", "realloc" };

        /// Whether the sentinel of the value of `start` is lost. `start_plain` says that the
        /// value already is a slice without it: a sub-slice, or the result of peer type
        /// resolution with a plain slice. Such a value is lost when it is freed or stored.
        fn losesSentinel(self: Flow, start: u32, start_plain: bool, depth: u32) bool {
            if (depth > max_alias_depth) return false;
            const tree = self.file.tree;
            var current = start;
            var plain = start_plain;
            while (true) {
                const parent = self.parents[current];
                if (parent == 0) return false;
                const node: Ast.Node.Index = @enumFromInt(parent);
                switch (tree.nodeTag(node)) {
                    .grouped_expression, .@"try" => {},
                    .@"catch", .@"orelse" => {
                        const lhs, const rhs = tree.nodeData(node).node_and_node;
                        const other = if (@intFromEnum(lhs) == current) rhs else lhs;
                        if (self.mergesWithPlain(other, &plain, 0)) return true;
                    },
                    .@"if", .if_simple => {
                        const full = tree.fullIf(node) orelse return false;
                        if (@intFromEnum(full.ast.cond_expr) == current) return false;
                        const else_expr = full.ast.else_expr.unwrap() orelse return false;
                        const other = if (@intFromEnum(full.ast.then_expr) == current) else_expr else full.ast.then_expr;
                        if (self.mergesWithPlain(other, &plain, 0)) return true;
                    },
                    .switch_case_one, .switch_case_inline_one, .switch_case, .switch_case_inline => {
                        const case = tree.fullSwitchCase(node) orelse return false;
                        if (@intFromEnum(case.ast.target_expr) != current) return false;
                        current = self.parents[parent];
                        const full_switch = tree.fullSwitch(@enumFromInt(current)) orelse return false;
                        for (full_switch.ast.cases) |other_case| {
                            if (other_case == node) continue;
                            const other = tree.fullSwitchCase(other_case) orelse continue;
                            if (self.mergesWithPlain(other.ast.target_expr, &plain, 0)) return true;
                        }
                        continue;
                    },
                    .@"break" => {
                        const target = self.breakTarget(parent) orelse return false;
                        if (self.breaksMergeWithPlain(target, parent, &plain, 0)) return true;
                        current = target;
                        continue;
                    },
                    .slice_open, .slice, .slice_sentinel => {
                        const full = tree.fullSlice(node) orelse return false;
                        if (@intFromEnum(full.ast.sliced) != current) return false;
                        switch (tree.nodeTag(node)) {
                            .slice => plain = true,
                            .slice_open => {},
                            else => return false,
                        }
                    },
                    .simple_var_decl, .local_var_decl, .global_var_decl, .aligned_var_decl => {
                        const full = tree.fullVarDecl(node) orelse return false;
                        if (full.ast.init_node.unwrap() != @as(Ast.Node.Index, @enumFromInt(current))) return false;
                        if (full.ast.type_node.unwrap()) |type_node| return isPlainSlice(self.file.expr(@intFromEnum(type_node)));
                        return self.localLosesSentinel(parent, plain, depth);
                    },
                    .call, .call_comma, .call_one, .call_one_comma => return self.callLosesSentinel(parent, current, plain, depth),
                    .@"return" => return !self.in_callee and isPlainSlice(self.returnType(parent)),
                    else => return isPlainSlice(self.expectedType(current, 0)),
                }
                current = parent;
            }
        }

        fn isPlainSlice(type_expr: ?types.Expr) bool {
            const sentinel = (type_expr orelse return false).sliceSentinel() orelse return false;
            return !sentinel;
        }

        /// Looks at a value that peer type resolution merges with the allocation. True when
        /// its declared type is a plain slice, which loses the sentinel on the spot. A plain
        /// allocation sets `plain`: whether the branches meet at run time is not known, so
        /// this only matters when the result is freed or stored.
        fn mergesWithPlain(self: Flow, other: Ast.Node.Index, plain: *bool, depth: u32) bool {
            if (depth > max_alias_depth) return false;
            const tree = self.file.tree;
            if (control_flow.neverYieldsValue(tree, @intFromEnum(other))) return false;
            switch (tree.nodeTag(other)) {
                .grouped_expression => return self.mergesWithPlain(tree.nodeData(other).node_and_token[0], plain, depth + 1),
                .@"try" => return self.mergesWithPlain(tree.nodeData(other).node, plain, depth + 1),
                .block, .block_semicolon, .block_two, .block_two_semicolon => return self.breaksMergeWithPlain(@intFromEnum(other), 0, plain, depth + 1),
                .@"catch", .@"orelse" => {
                    const lhs, const rhs = tree.nodeData(other).node_and_node;
                    return self.mergesWithPlain(lhs, plain, depth + 1) or self.mergesWithPlain(rhs, plain, depth + 1);
                },
                else => {},
            }
            var buffer: [1]Ast.Node.Index = undefined;
            if (tree.fullCall(&buffer, other)) |call| {
                if (methodName(tree, call.ast.fn_expr)) |method| {
                    for (plain_allocations) |name| {
                        if (std.mem.eql(u8, method, name)) plain.* = true;
                    }
                }
            }
            return isPlainSlice(self.file.expr(@intFromEnum(other)).declaredType());
        }

        /// The labeled block, loop or `switch` that a `break` with a value leaves.
        fn breakTarget(self: Flow, break_node: u32) ?u32 {
            const tree = self.file.tree;
            const label_token = tree.nodeData(@enumFromInt(break_node)).opt_token_and_opt_node[0].unwrap() orelse return null;
            const label = tree.tokenSlice(label_token);
            var node = self.parents[break_node];
            while (node != 0) : (node = self.parents[node]) {
                const first = tree.firstToken(@enumFromInt(node));
                if (tree.tokenTag(first) != .identifier or tree.tokenTag(first + 1) != .colon) continue;
                if (std.mem.eql(u8, tree.tokenSlice(first), label)) return node;
            }
            return null;
        }

        /// `mergesWithPlain` of the values that the other `break`s give to `target`.
        fn breaksMergeWithPlain(self: Flow, target: u32, break_node: u32, plain: *bool, depth: u32) bool {
            const tree = self.file.tree;
            for (tree.nodes.items(.tag), 0..) |tag, i| {
                if (tag != .@"break" or i == break_node) continue;
                if (self.breakTarget(@intCast(i)) != target) continue;
                const value = tree.nodeData(@enumFromInt(i)).opt_token_and_opt_node[1].unwrap() orelse continue;
                if (self.mergesWithPlain(value, plain, depth)) return true;
            }
            return false;
        }

        /// A local without a type annotation has the type of its value, so the sentinel is
        /// lost only where a use of the local loses it.
        fn localLosesSentinel(self: Flow, decl_node: u32, plain: bool, depth: u32) bool {
            const bindings = self.file.bindings;
            for (0..bindings.declCount()) |index| {
                if (bindings.decl(@enumFromInt(index)).node != decl_node) continue;
                return self.useLosesSentinel(@enumFromInt(index), plain, depth);
            }
            return false;
        }

        fn useLosesSentinel(self: Flow, id: DeclId, plain: bool, depth: u32) bool {
            const bindings = self.file.bindings;
            for (self.file.tree.nodes.items(.tag), 0..) |tag, i| {
                if (tag != .identifier or bindings.resolve(@intCast(i)) != id) continue;
                if (self.losesSentinel(@intCast(i), plain, depth + 1)) return true;
            }
            return false;
        }

        /// The type that the context of `node` asks for, or null when it asks for none or
        /// the rule does not know it.
        fn expectedType(self: Flow, node: u32, depth: u32) ?types.Expr {
            if (depth > max_alias_depth) return null;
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
                    self.expectedType(parent, depth + 1) orelse return null;
                const container = init_type.payloadType().container() orelse return null;
                return container.fieldType(types.identifierName(tree, name_token) orelse return null);
            }
            if (tree.fullArrayInit(&buffer, parent_node)) |array_init| {
                const init_type = if (array_init.ast.type_expr.unwrap()) |type_expr|
                    self.file.expr(@intFromEnum(type_expr))
                else
                    self.expectedType(parent, depth + 1) orelse return null;
                return init_type.payloadType().elementType();
            }

            switch (tree.nodeTag(parent_node)) {
                .assign => {
                    const lhs, const rhs = tree.nodeData(parent_node).node_and_node;
                    if (rhs != child) return null;
                    return self.file.expr(@intFromEnum(lhs)).declaredType();
                },
                .@"return" => return self.returnType(parent),
                .simple_var_decl, .local_var_decl, .global_var_decl, .aligned_var_decl => {
                    const full = tree.fullVarDecl(parent_node) orelse return null;
                    return self.file.expr(@intFromEnum(full.ast.type_node.unwrap() orelse return null));
                },
                .builtin_call, .builtin_call_comma, .builtin_call_two, .builtin_call_two_comma => {
                    const name = type_exprs.builtinCallName(tree, parent) orelse return null;
                    const params = tree.builtinCallParams(&buffer, parent_node) orelse return null;
                    if (std.mem.eql(u8, name, "@as")) {
                        if (params.len != 2 or params[1] != child) return null;
                        return self.file.expr(@intFromEnum(params[0]));
                    }
                    if (std.mem.eql(u8, name, "@unionInit")) {
                        if (params.len != 3 or params[2] != child or tree.nodeTag(params[1]) != .string_literal) return null;
                        const quoted = tree.tokenSlice(tree.nodeMainToken(params[1]));
                        const container = self.file.expr(@intFromEnum(params[0])).container() orelse return null;
                        return container.fieldType(quoted[1 .. quoted.len - 1]);
                    }
                    return null;
                },
                else => return null,
            }
        }

        fn returnType(self: Flow, node: u32) ?types.Expr {
            const tree = self.file.tree;
            var current = self.parents[node];
            while (current != 0) : (current = self.parents[current]) {
                if (tree.nodeTag(@enumFromInt(current)) != .fn_decl) continue;
                var buffer: [1]Ast.Node.Index = undefined;
                const proto = tree.fullFnProto(&buffer, @enumFromInt(current)) orelse return null;
                return self.file.expr(@intFromEnum(proto.ast.return_type.unwrap() orelse return null));
            }
            return null;
        }

        /// Whether passing the value `argument` to a call loses its sentinel: `free` of a
        /// plain slice, a container of plain slices that keeps it, or a `[]T` parameter of a
        /// function that frees or stores it.
        fn callLosesSentinel(self: Flow, call_node: u32, argument: u32, plain: bool, depth: u32) bool {
            const tree = self.file.tree;
            var buffer: [1]Ast.Node.Index = undefined;
            const call = tree.fullCall(&buffer, @enumFromInt(call_node)) orelse return false;
            const argument_node: Ast.Node.Index = @enumFromInt(argument);
            if (call.ast.fn_expr == argument_node) return false;

            if (methodName(tree, call.ast.fn_expr)) |method| {
                if (plain and std.mem.eql(u8, method, "free")) return true;
                for (storing_methods) |storing| {
                    if (std.mem.eql(u8, method, storing)) {
                        const receiver = tree.nodeData(call.ast.fn_expr).node_and_token[0];
                        if (self.holdsPlainSlices(self.file.expr(@intFromEnum(receiver)))) return true;
                        break;
                    }
                }
            }

            const call_expr = self.file.expr(call_node);
            const callee = call_expr.callee() orelse return false;
            const function = callee.function;
            // The uses of a parameter are followed in the file of the call only.
            if (function.file != self.file) return false;
            var proto_buffer: [1]Ast.Node.Index = undefined;
            const proto = tree.fullFnProto(&proto_buffer, @enumFromInt(function.node)) orelse return false;
            var params = proto.iterate(tree);
            var index: u32 = 0;
            while (params.next()) |param| : (index += 1) {
                const passed = callee.argument(call_expr, index) orelse continue;
                if (passed.node != argument) continue;
                if (!isPlainSlice(self.file.expr(@intFromEnum(param.type_expr orelse return false)))) return false;
                return self.parameterLosesSentinel(param.name_token orelse return false, depth);
            }
            return false;
        }

        /// Whether the function frees or stores the plain slice that its parameter holds.
        fn parameterLosesSentinel(self: Flow, name_token: Ast.TokenIndex, depth: u32) bool {
            var in_callee = self;
            in_callee.in_callee = true;
            const bindings = self.file.bindings;
            for (0..bindings.declCount()) |index| {
                if (bindings.decl(@enumFromInt(index)).name_token != name_token) continue;
                return in_callee.useLosesSentinel(@enumFromInt(index), true, depth + 1);
            }
            return false;
        }

        /// Whether the declared type of `receiver` is a generic type over plain slices, such as
        /// `std.ArrayList([]u8)`, and none with a sentinel.
        fn holdsPlainSlices(self: Flow, receiver: types.Expr) bool {
            _ = self;
            const declared = receiver.declaredType() orelse return false;
            const container_type = declared.pointeeOrSelf();
            var buffer: [1]Ast.Node.Index = undefined;
            const call = container_type.file.tree.fullCall(&buffer, @enumFromInt(container_type.node)) orelse return false;
            var plain = false;
            for (call.ast.params) |param| {
                const sentinel = container_type.at(param).sliceSentinel() orelse continue;
                if (sentinel) return false;
                plain = true;
            }
            return plain;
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
