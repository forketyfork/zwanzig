//! Recognizes calls of the assertion functions of `std.testing` and `std.debug`.

const std = @import("std");
const Ast = std.zig.Ast;
const Bindings = @import("bindings.zig").Bindings;
const Source = @import("source.zig").Source;

/// An assertion function of the standard library.
pub const Assertion = struct {
    namespace: enum { testing, debug },
    /// The name in its namespace: `assert` also for a call of `const check = std.debug.assert;`.
    name: []const u8,

    pub const Kind = enum {
        /// The first argument is true.
        boolean,
        /// The first two arguments are equal.
        equality,
    };

    /// What the code after the call can rely on; null when that is nothing about the arguments.
    pub fn kind(self: Assertion) ?Kind {
        const boolean = [_][]const u8{ "expect", "assert" };
        const equality = [_][]const u8{
            "expectEqual",
            "expectEqualStrings",
            "expectEqualSlices",
            "expectEqualDeep",
            "expectApproxEqAbs",
            "expectApproxEqRel",
        };
        if (isOneOf(self.name, &boolean)) return .boolean;
        if (isOneOf(self.name, &equality)) return .equality;
        return null;
    }
};

const testing_functions = [_][]const u8{
    "expect",
    "expectEqual",
    "expectEqualStrings",
    "expectEqualSlices",
    "expectEqualDeep",
    "expectApproxEqAbs",
    "expectApproxEqRel",
    "expectError",
    "expectFmt",
};

/// The number of `const` declarations that one name is followed through. It only stops
/// declarations that refer to each other, which do not compile.
const max_aliases = 16;

/// The assertion function that the callee of a call refers to, through any `const` declarations of
/// the file. With `bare_names`, every callee that has the plain name of an assertion function
/// counts as one of `std.testing`, whatever it refers to.
pub fn resolve(src: *Source, callee: Ast.Node.Index, bare_names: bool) std.mem.Allocator.Error!?Assertion {
    const tree = try src.ast();
    const node = @intFromEnum(callee);
    if (bare_names and tree.nodes.items(.tag)[node] == .identifier) {
        const name = tree.tokenSlice(tree.nodes.items(.main_token)[node]);
        if (std.mem.eql(u8, name, "assert") or isOneOf(name, &testing_functions)) {
            return .{ .namespace = .testing, .name = name };
        }
    }
    const resolver: Resolver = .{ .tree = tree, .bindings = try src.bindings() };
    return resolver.function(node, max_aliases);
}

const Resolver = struct {
    tree: *const Ast,
    bindings: *const Bindings,

    const Namespace = enum { std, testing, debug };

    fn function(self: Resolver, node: u32, aliases_left: u32) ?Assertion {
        switch (self.tree.nodes.items(.tag)[node]) {
            .identifier => {
                if (aliases_left == 0) return null;
                return self.function(self.aliasedExpr(node) orelse return null, aliases_left - 1);
            },
            .field_access => {
                const base, const name_token = self.tree.nodes.items(.data)[node].node_and_token;
                const name = self.tree.tokenSlice(name_token);
                switch (self.namespace(@intFromEnum(base), aliases_left) orelse return null) {
                    .testing => if (isOneOf(name, &testing_functions)) return .{ .namespace = .testing, .name = name },
                    .debug => if (std.mem.eql(u8, name, "assert")) return .{ .namespace = .debug, .name = name },
                    .std => {},
                }
                return null;
            },
            else => return null,
        }
    }

    fn namespace(self: Resolver, node: u32, aliases_left: u32) ?Namespace {
        switch (self.tree.nodes.items(.tag)[node]) {
            .identifier => {
                if (std.mem.eql(u8, self.tree.tokenSlice(self.tree.nodes.items(.main_token)[node]), "std")) return .std;
                if (aliases_left == 0) return null;
                return self.namespace(self.aliasedExpr(node) orelse return null, aliases_left - 1);
            },
            .field_access => {
                const base, const name_token = self.tree.nodes.items(.data)[node].node_and_token;
                if (self.namespace(@intFromEnum(base), aliases_left) != .std) return null;
                const name = self.tree.tokenSlice(name_token);
                if (std.mem.eql(u8, name, "testing")) return .testing;
                if (std.mem.eql(u8, name, "debug")) return .debug;
                return null;
            },
            .builtin_call, .builtin_call_comma, .builtin_call_two, .builtin_call_two_comma => {
                return if (self.isImportOfStd(node)) .std else null;
            },
            else => return null,
        }
    }

    /// The initializer of the `const` that the identifier refers to.
    fn aliasedExpr(self: Resolver, identifier: u32) ?u32 {
        const id = self.bindings.resolve(identifier) orelse return null;
        const decl = self.bindings.decl(id);
        switch (decl.kind) {
            .container_var, .local_var => {},
            .container_fn, .param, .capture => return null,
        }
        const var_decl = self.tree.fullVarDecl(@enumFromInt(decl.node)) orelse return null;
        if (self.tree.tokens.items(.tag)[var_decl.ast.mut_token] != .keyword_const) return null;
        return @intFromEnum(var_decl.ast.init_node.unwrap() orelse return null);
    }

    fn isImportOfStd(self: Resolver, node: u32) bool {
        if (!std.mem.eql(u8, self.tree.tokenSlice(self.tree.nodes.items(.main_token)[node]), "@import")) return false;
        var buf: [2]Ast.Node.Index = undefined;
        const params = self.tree.builtinCallParams(&buf, @enumFromInt(node)) orelse return false;
        if (params.len != 1) return false;
        const path = @intFromEnum(params[0]);
        if (self.tree.nodes.items(.tag)[path] != .string_literal) return false;
        return std.mem.eql(u8, self.tree.tokenSlice(self.tree.nodes.items(.main_token)[path]), "\"std\"");
    }
};

fn isOneOf(name: []const u8, names: []const []const u8) bool {
    for (names) |candidate| {
        if (std.mem.eql(u8, name, candidate)) return true;
    }
    return false;
}

const CallCollector = struct {
    src: *Source,
    bare_names: bool,
    found: [8]?Assertion = @splat(null),
    count: usize = 0,

    /// Resolves the callee of each call statement `callee(...)` of the function `name`.
    fn run(self: *CallCollector, tree: *const Ast) !void {
        for (tree.nodes.items(.tag), 0..) |tag, node| {
            switch (tag) {
                .call, .call_comma, .call_one, .call_one_comma => {},
                else => continue,
            }
            var buf: [1]Ast.Node.Index = undefined;
            const call = tree.fullCall(&buf, @enumFromInt(node)) orelse continue;
            self.found[self.count] = try resolve(self.src, call.ast.fn_expr, self.bare_names);
            self.count += 1;
        }
    }
};

fn expectResolved(code: [:0]const u8, bare_names: bool, expected: []const ?Assertion) !void {
    var src = Source.init(std.testing.allocator, "test.zig", code);
    defer src.deinit();
    var calls: CallCollector = .{ .src = &src, .bare_names = bare_names };
    try calls.run(try src.ast());

    try std.testing.expectEqual(expected.len, calls.count);
    for (expected, calls.found[0..calls.count]) |want, found| {
        try std.testing.expectEqual(want == null, found == null);
        if (want) |assertion| {
            try std.testing.expectEqual(assertion.namespace, found.?.namespace);
            try std.testing.expectEqualStrings(assertion.name, found.?.name);
        }
    }
}

const debug_assert: Assertion = .{ .namespace = .debug, .name = "assert" };
const testing_expect: Assertion = .{ .namespace = .testing, .name = "expect" };

test "an assertion function is followed through declarations in any order and container" {
    try expectResolved(
        \\const check = assert;
        \\const assert = debug.assert;
        \\const debug = @import("std").debug;
        \\fn root() void {
        \\    check(true);
        \\    std.debug.assert(true);
        \\}
        \\const Nested = struct {
        \\    const expect = std.testing.expect;
        \\    fn f() void {
        \\        expect(true);
        \\        const t = std.testing;
        \\        t.expect(true);
        \\    }
        \\};
    , false, &.{ debug_assert, debug_assert, testing_expect, testing_expect });
}

test "a name that refers to something else is not an assertion function" {
    try expectResolved(
        \\const std = @import("std");
        \\const testing = struct {
        \\    fn expect(_: bool) void {}
        \\};
        \\fn assert(_: bool) void {}
        \\const print = std.debug.print;
        \\var changing = std.debug.assert;
        \\fn f(expect: fn (bool) void) void {
        \\    testing.expect(true);
        \\    assert(true);
        \\    print(true);
        \\    changing(true);
        \\    expect(true);
        \\    undeclared(true);
        \\}
    , false, &.{ null, null, null, null, null, null });
}

test "declarations that refer to each other are not followed forever" {
    try expectResolved(
        \\const a = b;
        \\const b = a;
        \\fn f() void {
        \\    a(true);
        \\    a.assert(true);
        \\}
    , false, &.{ null, null });
}

test "bare names count whatever they refer to" {
    try expectResolved(
        \\fn assert(_: bool) void {}
        \\fn f() void {
        \\    assert(true);
        \\    expect(true);
        \\    other(true);
        \\}
    , true, &.{ .{ .namespace = .testing, .name = "assert" }, testing_expect, null });
}

test "Assertion.kind" {
    try std.testing.expectEqual(Assertion.Kind.boolean, debug_assert.kind().?);
    try std.testing.expectEqual(Assertion.Kind.equality, (Assertion{ .namespace = .testing, .name = "expectEqual" }).kind().?);
    try std.testing.expectEqual(null, (Assertion{ .namespace = .testing, .name = "expectError" }).kind());
}
