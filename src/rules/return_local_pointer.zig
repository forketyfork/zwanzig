const std = @import("std");
const Rule = @import("../rule.zig").Rule;
const Source = @import("../source.zig").Source;
const Diagnostic = @import("../diagnostic.zig").Diagnostic;
const RuleError = @import("../rule.zig").RuleError;
const ast_walk = @import("../ast_walk.zig");
const allocator_utils = @import("../analysis/allocator_utils.zig");
const types = @import("../semantic/types.zig");
const ComptimeKnown = @import("../semantic/comptime_known.zig").ComptimeKnown;
const DeclId = @import("../bindings.zig").DeclId;

const Ast = std.zig.Ast;

/// Rule that detects returning pointers or slices derived from local stack variables.
///
/// This catches use-after-return bugs where a function returns a slice or pointer
/// that points to a local buffer which goes out of scope when the function returns.
///
/// Example of buggy code:
/// ```zig
/// fn getMembers() []const Node.Index {
///     var buf: [2]Node.Index = undefined;  // local buffer
///     return tree.containerDeclTwo(&buf, node).ast.members;  // returns slice pointing to buf
/// }
/// ```
pub const ReturnLocalPointerRule = struct {
    pub const rule: Rule = .{
        .name = "return-local-ptr",
        .default_severity = .warning,
        .checkFn = check,
    };

    const LocalArray = struct {
        id: DeclId,
        name: []const u8,
        fn_node: u32,
    };

    fn check(
        src: *Source,
        allocator: std.mem.Allocator,
        diagnostics: *std.ArrayList(Diagnostic),
    ) RuleError!void {
        const file = try src.semantics();

        var locals: std.ArrayList(LocalArray) = .empty;
        defer locals.deinit(allocator);
        try collectLocalArrays(allocator, file, &locals);
        if (locals.items.len == 0) return;

        for (file.tree.nodes.items(.tag), 0..) |tag, node| {
            if (tag == .fn_decl) try checkFunction(src, allocator, diagnostics, file, @intCast(node), locals.items);
        }
    }

    fn checkFunction(
        src: *Source,
        allocator: std.mem.Allocator,
        diagnostics: *std.ArrayList(Diagnostic),
        file: *const types.File,
        fn_node: u32,
        locals: []const LocalArray,
    ) RuleError!void {
        const has_local = for (locals) |local| {
            if (local.fn_node == fn_node) break true;
        } else false;
        if (!has_local or !returnsPointer(file, fn_node)) return;

        var returns: ReturnCollector = .{ .allocator = allocator };
        defer returns.nodes.deinit(allocator);
        try returns.scan(file.tree, @intFromEnum(file.tree.nodeData(@enumFromInt(fn_node)).node_and_node[1]));

        for (returns.nodes.items) |return_node| {
            const value = file.tree.nodeData(@enumFromInt(return_node)).opt_node.unwrap() orelse continue;
            for (locals) |local| {
                if (local.fn_node != fn_node) continue;
                const derivation: Derivation = .{ .local = local };
                if (!derivation.includes(file.expr(@intFromEnum(value)), 0)) continue;

                const loc = try src.tokenLocation(file.tree.nodeMainToken(@enumFromInt(return_node)));
                const message = try std.fmt.allocPrint(
                    allocator,
                    "returning slice/pointer derived from local variable '{s}' - the local goes out of scope",
                    .{local.name},
                );
                defer allocator.free(message);

                const diag = try Diagnostic.initAtLocation(
                    allocator,
                    src.getFilePath(),
                    rule.name,
                    .warning,
                    message,
                    loc.line,
                    loc.column,
                );
                try diagnostics.append(allocator, diag);
                break;
            }
        }
    }

    /// Collects the `return` nodes of a function body without those of the functions nested in it.
    const ReturnCollector = struct {
        allocator: std.mem.Allocator,
        nodes: std.ArrayList(u32) = .empty,

        fn scan(self: *ReturnCollector, tree: *const Ast, node: u32) std.mem.Allocator.Error!void {
            if (node == 0) return;
            switch (tree.nodeTag(@enumFromInt(node))) {
                .fn_decl, .test_decl => return,
                .@"return" => try self.nodes.append(self.allocator, node),
                else => {},
            }
            try ast_walk.walkChildren(ReturnCollector, tree, node, self, visitChild);
        }

        fn visitChild(tree: *const Ast, child: u32, self: *ReturnCollector) std.mem.Allocator.Error!void {
            try self.scan(tree, child);
        }
    };

    fn returnsPointer(file: *const types.File, fn_node: u32) bool {
        var buffer: [1]Ast.Node.Index = undefined;
        const proto = file.tree.fullFnProto(&buffer, @enumFromInt(fn_node)) orelse return false;
        const return_type = file.expr(@intFromEnum(proto.ast.return_type.unwrap() orelse return false));
        return switch (return_type.payloadType().shape()) {
            .pointer, .slice => true,
            .pointer_free, .other => false,
        };
    }

    /// The `var` locals that hold an array in the stack frame. A `const` is less likely to be a
    /// buffer.
    fn collectLocalArrays(allocator: std.mem.Allocator, file: *const types.File, out: *std.ArrayList(LocalArray)) RuleError!void {
        for (0..file.bindings.declCount()) |index| {
            const id: DeclId = @enumFromInt(index);
            const decl = file.bindings.decl(id);
            if (decl.kind != .local_var) continue;
            const full = file.tree.fullVarDecl(@enumFromInt(decl.node)) orelse continue;
            if (file.isConst(full)) continue;
            const fn_node = file.bindings.enclosingFunction(decl.scope) orelse continue;

            const declared = if (full.ast.type_node.unwrap()) |type_node|
                file.expr(@intFromEnum(type_node))
            else if (full.ast.init_node.unwrap()) |init_node|
                file.expr(@intFromEnum(init_node)).valueType() orelse continue
            else
                continue;
            if (!declared.isArrayType()) continue;

            const known: ComptimeKnown = .{ .file = file, .fn_node = fn_node };
            if (known.isComptimeStorage(decl)) continue;
            try out.append(allocator, .{ .id = id, .name = file.tree.tokenSlice(decl.name_token), .fn_node = fn_node });
        }
    }

    /// Whether a returned expression points into the memory of one local array.
    const Derivation = struct {
        local: LocalArray,

        const max_depth = 4;

        fn includes(self: Derivation, expr: types.Expr, depth: u8) bool {
            if (depth > max_depth) return false;
            const tree = expr.file.tree;

            switch (expr.tag()) {
                .identifier => {
                    if (self.isLocal(expr)) return true;
                    if (!expr.file.isLocalOf(expr.node, self.local.fn_node)) return false;
                    const decl = expr.file.varDeclOf(expr.node) orelse return false;
                    return self.includes(expr.at(decl.ast.init_node.unwrap() orelse return false), depth + 1);
                },
                // `&local`, `&local[i]`
                .address_of => {
                    const operand = expr.at(expr.data().node);
                    if (operand.tag() == .array_access) return self.isLocal(operand.at(operand.data().node_and_node[0]));
                    return self.isLocal(operand);
                },
                // `local[0..]`, `func(&local)[0..]`
                .slice, .slice_open, .slice_sentinel => {
                    const slice = tree.fullSlice(@enumFromInt(expr.node)) orelse return false;
                    return self.includes(expr.at(slice.ast.sliced), depth + 1);
                },
                // `func(&local).field.subfield`
                .field_access => return self.includes(expr.at(expr.data().node_and_token[0]), depth + 1),
                // `func(&local)`
                .call, .call_comma, .call_one, .call_one_comma => {
                    // `allocator.dupe(u8, &buf)` copies into new memory, which outlives the local.
                    if (isAllocatorResultCall(expr, self.local.fn_node)) return false;
                    var buffer: [1]Ast.Node.Index = undefined;
                    const call = tree.fullCall(&buffer, @enumFromInt(expr.node)) orelse return false;
                    for (call.ast.params) |param| {
                        var finder: AddressFinder = .{ .file = expr.file, .local = self.local.id };
                        ast_walk.walk(AddressFinder, tree, @intFromEnum(param), &finder) catch unreachable;
                        if (finder.stop) return true;
                    }
                    return false;
                },
                .@"switch", .switch_comma => {
                    for (tree.switchFull(@enumFromInt(expr.node)).ast.cases) |case_node| {
                        const case = tree.fullSwitchCase(case_node) orelse continue;
                        if (self.includes(expr.at(case.ast.target_expr), depth + 1)) return true;
                    }
                    return false;
                },
                .@"if", .if_simple => {
                    const full = tree.fullIf(@enumFromInt(expr.node)) orelse return false;
                    if (self.includes(expr.at(full.ast.then_expr), depth + 1)) return true;
                    const else_expr = full.ast.else_expr.unwrap() orelse return false;
                    return self.includes(expr.at(else_expr), depth + 1);
                },
                else => return false,
            }
        }

        fn isLocal(self: Derivation, expr: types.Expr) bool {
            return expr.tag() == .identifier and expr.file.bindings.resolve(expr.node) == self.local.id;
        }
    };

    /// Stops at `&local`.
    const AddressFinder = struct {
        file: *const types.File,
        local: DeclId,
        stop: bool = false,

        pub fn visit(self: *AddressFinder, tree: *const Ast, node: u32, tag: Ast.Node.Tag) error{}!void {
            if (tag != .address_of) return;
            const operand = tree.nodeData(@enumFromInt(node)).node;
            if (tree.nodeTag(operand) != .identifier) return;
            if (self.file.bindings.resolve(@intFromEnum(operand)) == self.local) self.stop = true;
        }
    };

    /// A call of an allocating method on an allocator that the function did not create: one
    /// named like `allocator` or `std.heap.page_allocator`, the result of `x.allocator()`, or a
    /// value of the declared type `std.mem.Allocator`. A local allocator may hand out memory of a
    /// local buffer, as a `FixedBufferAllocator` over one does, so it does not count.
    fn isAllocatorResultCall(call: types.Expr, fn_node: u32) bool {
        const tree = call.file.tree;
        var buffer: [1]Ast.Node.Index = undefined;
        const full = tree.fullCall(&buffer, @enumFromInt(call.node)) orelse return false;
        const callee = call.at(full.ast.fn_expr);
        if (callee.tag() != .field_access) return false;
        const base_node, const method_token = callee.data().node_and_token;
        const method = tree.tokenSlice(method_token);
        if (!allocator_utils.isAllocatingMethod(method)) return false;
        if (copiesPointers(call, method, full.ast.params)) return false;

        const base = call.at(base_node);
        const root = receiverRoot(base) orelse return false;
        if (call.file.isLocalOf(root.node, fn_node)) return false;

        if (allocator_utils.isAllocatorExpr(tree, null, base.node) or isAllocatorMethodResult(base)) return true;
        const declared = base.declaredType() orelse return false;
        return declared.isStdAllocator();
    }

    /// `dupe` copies the elements, not what they point to: `gpa.dupe([]u8, &.{&buf})` still holds
    /// a pointer to `buf`. Only a copy of plain values, such as `u8`, is independent of the local.
    fn copiesPointers(call: types.Expr, method: []const u8, params: []const Ast.Node.Index) bool {
        const dupes = [_][]const u8{ "dupe", "dupeZ", "dupeSentinel" };
        for (dupes) |dupe| {
            if (!std.mem.eql(u8, method, dupe)) continue;
            return params.len == 0 or call.at(params[0]).shape() != .pointer_free;
        }
        return false;
    }

    /// The identifier at the root of `a`, `a.b.c` or `a.b()`.
    fn receiverRoot(expr: types.Expr) ?types.Expr {
        var current = expr;
        while (true) {
            switch (current.tag()) {
                .identifier => return current,
                .field_access => current = current.at(current.data().node_and_token[0]),
                .call_one, .call_one_comma => current = current.at(current.data().node_and_opt_node[0]),
                else => return null,
            }
        }
    }

    fn isAllocatorMethodResult(expr: types.Expr) bool {
        const tree = expr.file.tree;
        var buffer: [1]Ast.Node.Index = undefined;
        const full = tree.fullCall(&buffer, @enumFromInt(expr.node)) orelse return false;
        if (full.ast.params.len != 0 or tree.nodeTag(full.ast.fn_expr) != .field_access) return false;
        return std.mem.eql(u8, tree.tokenSlice(tree.nodeData(full.ast.fn_expr).node_and_token[1]), "allocator");
    }
};

test "detects return of field access on call with local buffer" {
    const allocator = std.testing.allocator;

    const source_text =
        \\fn bad() []const u32 {
        \\    var buf: [2]u32 = undefined;
        \\    return getSlice(&buf).data;
        \\}
    ;

    var src = Source.init(allocator, "test.zig", source_text);
    defer src.deinit();
    var diagnostics: std.ArrayList(Diagnostic) = .empty;
    defer diagnostics.deinit(allocator);
    defer for (diagnostics.items) |*d| d.deinit(allocator);

    try ReturnLocalPointerRule.rule.check(&src, allocator, &diagnostics);

    try std.testing.expectEqual(1, diagnostics.items.len);
    try std.testing.expect(std.mem.containsAtLeast(u8, diagnostics.items[0].message, 1, "buf"));
}

test "allows return of non-local-derived value" {
    const allocator = std.testing.allocator;

    const source_text =
        \\fn good(external_buf: *[2]u32) []const u32 {
        \\    return getSlice(external_buf).data;
        \\}
    ;

    var src = Source.init(allocator, "test.zig", source_text);
    defer src.deinit();
    var diagnostics: std.ArrayList(Diagnostic) = .empty;
    defer diagnostics.deinit(allocator);
    defer for (diagnostics.items) |*d| d.deinit(allocator);

    try ReturnLocalPointerRule.rule.check(&src, allocator, &diagnostics);

    try std.testing.expectEqual(0, diagnostics.items.len);
}

test "detects return via switch expression" {
    const allocator = std.testing.allocator;

    const source_text =
        \\fn bad(tag: u8) []const u32 {
        \\    var buf: [2]u32 = undefined;
        \\    return switch (tag) {
        \\        0 => getSlice(&buf).data,
        \\        else => &.{},
        \\    };
        \\}
    ;

    var src = Source.init(allocator, "test.zig", source_text);
    defer src.deinit();
    var diagnostics: std.ArrayList(Diagnostic) = .empty;
    defer diagnostics.deinit(allocator);
    defer for (diagnostics.items) |*d| d.deinit(allocator);

    try ReturnLocalPointerRule.rule.check(&src, allocator, &diagnostics);

    try std.testing.expectEqual(1, diagnostics.items.len);
}

test "detects return of address of local buffer" {
    const allocator = std.testing.allocator;

    const source_text =
        \\fn bad() *[2]u32 {
        \\    var buf: [2]u32 = undefined;
        \\    return &buf;
        \\}
    ;

    var src = Source.init(allocator, "test.zig", source_text);
    defer src.deinit();
    var diagnostics: std.ArrayList(Diagnostic) = .empty;
    defer diagnostics.deinit(allocator);
    defer for (diagnostics.items) |*d| d.deinit(allocator);

    try ReturnLocalPointerRule.rule.check(&src, allocator, &diagnostics);

    try std.testing.expectEqual(1, diagnostics.items.len);
}

test "detects return of slice derived from local buffer" {
    const allocator = std.testing.allocator;

    const source_text =
        \\fn bad() []const u32 {
        \\    var buf: [2]u32 = undefined;
        \\    return buf[0..];
        \\}
    ;

    var src = Source.init(allocator, "test.zig", source_text);
    defer src.deinit();
    var diagnostics: std.ArrayList(Diagnostic) = .empty;
    defer diagnostics.deinit(allocator);
    defer for (diagnostics.items) |*d| d.deinit(allocator);

    try ReturnLocalPointerRule.rule.check(&src, allocator, &diagnostics);

    try std.testing.expectEqual(1, diagnostics.items.len);
}

test "ignores non-pointer return type" {
    const allocator = std.testing.allocator;

    const source_text =
        \\fn count(items: *[2]u32) usize {
        \\    _ = items;
        \\    return 0;
        \\}
        \\
        \\fn good() usize {
        \\    var buf: [2]u32 = undefined;
        \\    return count(&buf);
        \\}
    ;

    var src = Source.init(allocator, "test.zig", source_text);
    defer src.deinit();
    var diagnostics: std.ArrayList(Diagnostic) = .empty;
    defer diagnostics.deinit(allocator);
    defer for (diagnostics.items) |*d| d.deinit(allocator);

    try ReturnLocalPointerRule.rule.check(&src, allocator, &diagnostics);

    try std.testing.expectEqual(0, diagnostics.items.len);
}
