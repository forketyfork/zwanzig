const std = @import("std");
const Rule = @import("../rule.zig").Rule;
const Source = @import("../source.zig").Source;
const Diagnostic = @import("../diagnostic.zig").Diagnostic;
const RuleError = @import("../rule.zig").RuleError;
const bindings_mod = @import("../bindings.zig");

const Ast = std.zig.Ast;
const Bindings = bindings_mod.Bindings;
const Decl = bindings_mod.Decl;
const DeclId = bindings_mod.DeclId;

/// Rule that detects variable shadowing.
///
/// This rule warns when a variable in an inner scope has the same name as a
/// variable in an outer scope, which can lead to subtle bugs where the
/// programmer thinks they're using one variable but actually using another.
///
/// Examples of detected issues:
/// - Function parameter shadowed by local variable
/// - Outer scope variable shadowed by inner block variable
/// - For/while loop variable shadowed by inner declaration
pub const ShadowedVariableRule = struct {
    pub const rule: Rule = .{
        .name = "shadowed-variable",
        .default_severity = .warning,
        .checkFn = check,
    };

    fn check(src: *Source, allocator: std.mem.Allocator, diagnostics: *std.ArrayList(Diagnostic)) RuleError!void {
        const tree = try src.ast();
        const bindings = try src.bindings();

        var index: u32 = 0;
        while (index < bindings.declCount()) : (index += 1) {
            const id: DeclId = @enumFromInt(index);
            const decl = bindings.decl(id);
            if (!isVariable(tree, decl)) continue;
            const name = tree.tokenSlice(decl.name_token);
            if (name[0] == '_') continue;
            if (!shadowsOuterVariable(tree, bindings, id)) continue;

            const loc = try src.tokenLocation(decl.name_token);
            const message = try std.fmt.allocPrint(
                allocator,
                "Variable '{s}' shadows a variable from an outer scope",
                .{name},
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
        }
    }

    /// Variables, captures and the parameters of functions with a body. The parameter names of
    /// a function type or of an `extern` prototype hide nothing, and a function is not a
    /// variable.
    fn isVariable(tree: *const Ast, decl: Decl) bool {
        return switch (decl.kind) {
            .container_var, .local_var, .capture => true,
            .param => tree.nodes.items(.tag)[decl.node] == .fn_decl,
            .container_fn => false,
        };
    }

    /// Whether a variable of the same name, declared earlier in an outer scope of the same
    /// container, is visible where `id` is declared. A container starts over: its members and
    /// the code inside them are not compared with the names around the container.
    fn shadowsOuterVariable(tree: *const Ast, bindings: *const Bindings, id: DeclId) bool {
        const decl = bindings.decl(id);
        const container = bindings.enclosingContainer(decl.scope);

        var next = bindings.outerDecl(id);
        while (next) |outer_id| : (next = bindings.outerDecl(outer_id)) {
            const outer = bindings.decl(outer_id);
            if (outer.scope == decl.scope) continue;
            if (bindings.enclosingContainer(outer.scope) != container) continue;
            if (!isVariable(tree, outer)) continue;
            // A container member is visible before its declaration, but only a member whose
            // declaration is complete counts as the earlier one.
            if (outer.kind == .container_var and tree.lastToken(@enumFromInt(outer.node)) >= decl.name_token) continue;
            return true;
        }
        return false;
    }
};

test "shadowed variable: parameter shadowed by local" {
    const allocator = std.testing.allocator;

    const source_text =
        \\fn foo(x: i32) void {
        \\    const x = 5;
        \\    _ = x;
        \\}
    ;

    var src = Source.init(allocator, "test.zig", source_text);
    defer src.deinit();

    var diagnostics: std.ArrayList(Diagnostic) = .empty;
    defer {
        for (diagnostics.items) |*diag| {
            diag.deinit(allocator);
        }
        diagnostics.deinit(allocator);
    }

    try ShadowedVariableRule.rule.checkFn(&src, allocator, &diagnostics);

    try std.testing.expectEqual(@as(usize, 1), diagnostics.items.len);
    try std.testing.expectEqualStrings("shadowed-variable", diagnostics.items[0].rule_id);
}

test "shadowed variable: outer block shadowed by inner block" {
    const allocator = std.testing.allocator;

    const source_text =
        \\fn foo() void {
        \\    const x = 5;
        \\    {
        \\        const x = 10;
        \\        _ = x;
        \\    }
        \\    _ = x;
        \\}
    ;

    var src = Source.init(allocator, "test.zig", source_text);
    defer src.deinit();

    var diagnostics: std.ArrayList(Diagnostic) = .empty;
    defer {
        for (diagnostics.items) |*diag| {
            diag.deinit(allocator);
        }
        diagnostics.deinit(allocator);
    }

    try ShadowedVariableRule.rule.checkFn(&src, allocator, &diagnostics);

    try std.testing.expectEqual(@as(usize, 1), diagnostics.items.len);
}

test "shadowed variable: no shadow for underscore prefix" {
    const allocator = std.testing.allocator;

    const source_text =
        \\fn foo(_x: i32) void {
        \\    const _x = 5;
        \\    _ = _x;
        \\}
    ;

    var src = Source.init(allocator, "test.zig", source_text);
    defer src.deinit();

    var diagnostics: std.ArrayList(Diagnostic) = .empty;
    defer {
        for (diagnostics.items) |*diag| {
            diag.deinit(allocator);
        }
        diagnostics.deinit(allocator);
    }

    try ShadowedVariableRule.rule.checkFn(&src, allocator, &diagnostics);

    try std.testing.expectEqual(@as(usize, 0), diagnostics.items.len);
}

test "shadowed variable: no shadow for different names" {
    const allocator = std.testing.allocator;

    const source_text =
        \\fn foo(x: i32) void {
        \\    const y = 5;
        \\    _ = x;
        \\    _ = y;
        \\}
    ;

    var src = Source.init(allocator, "test.zig", source_text);
    defer src.deinit();

    var diagnostics: std.ArrayList(Diagnostic) = .empty;
    defer {
        for (diagnostics.items) |*diag| {
            diag.deinit(allocator);
        }
        diagnostics.deinit(allocator);
    }

    try ShadowedVariableRule.rule.checkFn(&src, allocator, &diagnostics);

    try std.testing.expectEqual(@as(usize, 0), diagnostics.items.len);
}

test "shadowed variable: for loop payload shadowed" {
    const allocator = std.testing.allocator;

    const source_text =
        \\fn foo() void {
        \\    const items = [_]i32{1, 2, 3};
        \\    for (items) |item| {
        \\        const item = 0;
        \\        _ = item;
        \\    }
        \\}
    ;

    var src = Source.init(allocator, "test.zig", source_text);
    defer src.deinit();

    var diagnostics: std.ArrayList(Diagnostic) = .empty;
    defer {
        for (diagnostics.items) |*diag| {
            diag.deinit(allocator);
        }
        diagnostics.deinit(allocator);
    }

    try ShadowedVariableRule.rule.checkFn(&src, allocator, &diagnostics);

    try std.testing.expectEqual(@as(usize, 1), diagnostics.items.len);
}

test "shadowed variable: if payload shadowed" {
    const allocator = std.testing.allocator;

    const source_text =
        \\fn foo(opt: ?i32) void {
        \\    if (opt) |value| {
        \\        const value = 0;
        \\        _ = value;
        \\    }
        \\}
    ;

    var src = Source.init(allocator, "test.zig", source_text);
    defer src.deinit();

    var diagnostics: std.ArrayList(Diagnostic) = .empty;
    defer {
        for (diagnostics.items) |*diag| {
            diag.deinit(allocator);
        }
        diagnostics.deinit(allocator);
    }

    try ShadowedVariableRule.rule.checkFn(&src, allocator, &diagnostics);

    try std.testing.expectEqual(@as(usize, 1), diagnostics.items.len);
}

test "shadowed variable: nested containers don't leak scope" {
    const allocator = std.testing.allocator;

    const source_text =
        \\const Outer = struct {
        \\    const x = 1;
        \\    const Inner = struct {
        \\        const x = 2;
        \\    };
        \\};
    ;

    var src = Source.init(allocator, "test.zig", source_text);
    defer src.deinit();

    var diagnostics: std.ArrayList(Diagnostic) = .empty;
    defer {
        for (diagnostics.items) |*diag| {
            diag.deinit(allocator);
        }
        diagnostics.deinit(allocator);
    }

    try ShadowedVariableRule.rule.checkFn(&src, allocator, &diagnostics);

    // Container scopes are isolated, so this should not be a shadow
    try std.testing.expectEqual(@as(usize, 0), diagnostics.items.len);
}
