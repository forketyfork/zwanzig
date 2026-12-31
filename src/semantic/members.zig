//! Which containers a receiver can be: the ones among whose members `receiver.name` is looked
//! up. `Expr.container` gives the one container that a type expression denotes. This gives each
//! of several, as for `const impl = if (x) @import("a.zig") else @import("b.zig");`, and tells
//! whether these are all.
//!
//! A caller that acts on the absence of a use must treat "not all" as "any container".

const std = @import("std");
const control_flow = @import("../analysis/control_flow.zig");
const type_exprs = @import("../analysis/type_exprs.zig");
const types = @import("types.zig");

const Ast = std.zig.Ast;
const Container = types.Container;
const Expr = types.Expr;
const Error = std.mem.Allocator.Error;

pub const Receivers = struct {
    allocator: std.mem.Allocator,
    containers: std.ArrayList(Container) = .empty,
    /// Bounds the work for one receiver: each arm of a conditional can name another one.
    steps: u32 = 256,

    pub fn deinit(self: *Receivers) void {
        self.containers.deinit(self.allocator);
    }

    /// Adds the containers that `receiver`, a value or a type, can stand for in `receiver.name`.
    /// Returns true when these are all. A receiver without declarations in the analyzed files,
    /// such as a slice or `std.mem`, adds nothing and returns true.
    pub fn addAccessed(self: *Receivers, receiver: Expr) Error!bool {
        return self.addValue(receiver, types.max_depth);
    }

    /// The same for a type expression.
    pub fn addType(self: *Receivers, type_expr: Expr) Error!bool {
        return self.addDenoted(type_expr, types.max_depth);
    }

    fn addValue(self: *Receivers, value: Expr, depth: u32) Error!bool {
        if (depth == 0 or !self.step()) return false;
        const tree = value.file.tree;

        switch (value.tag()) {
            .string_literal, .multiline_string_literal, .slice, .slice_open, .slice_sentinel => return true,
            .grouped_expression => return self.addValue(value.at(value.data().node_and_token[0]), depth - 1),
            .@"try" => return self.addValue(value.at(value.data().node), depth - 1),
            else => {},
        }
        if (value.accessedType()) |accessed| return self.addDenoted(accessed, depth - 1);
        if (isOutside(value)) return true;

        switch (value.tag()) {
            .identifier => {
                // The type of an initializer that needs the name of a package to find it.
                const decl = value.file.varDeclOf(value.node) orelse return false;
                // A `comptime var` can hold another type by now. The type of a value stays.
                if (decl.ast.type_node != .none or decl.comptime_token != null) return false;
                const init = value.at(decl.ast.init_node.unwrap() orelse return false);
                return self.addValue(init, depth - 1);
            },
            .call, .call_comma, .call_one, .call_one_comma => {
                if (value.container()) |container| return self.add(container);
                var buffer: [1]Ast.Node.Index = undefined;
                const call = tree.fullCall(&buffer, @enumFromInt(value.node)) orelse return false;
                const fn_expr = value.at(call.ast.fn_expr);
                if (fn_expr.tag() != .field_access) return false;
                const holder, const name_token = fn_expr.data().node_and_token;
                const name = types.identifierName(tree, name_token) orelse return false;
                return self.addOfMember(value.at(holder), name, .result, depth - 1);
            },
            .field_access => {
                const holder, const name_token = value.data().node_and_token;
                const name = types.identifierName(tree, name_token) orelse return false;
                return self.addOfMember(value.at(holder), name, .value, depth - 1);
            },
            else => return self.addDenoted(value, depth - 1),
        }
    }

    const Use = enum { value, result };

    /// Adds what the member `name` of `holder` is, or what a call of it returns.
    fn addOfMember(self: *Receivers, holder: Expr, name: []const u8, use: Use, depth: u32) Error!bool {
        if (depth == 0) return false;
        var holders: Receivers = .{ .allocator = self.allocator, .steps = self.steps };
        defer holders.deinit();
        const is_complete = try holders.addValue(holder, depth);
        self.steps = holders.steps;
        if (!is_complete) return false;

        var found = false;
        for (holders.containers.items) |container| {
            // Code that names a member that one of the containers lacks does not use that one.
            if (!container.hasMember(name)) continue;
            found = true;
            const is_known = switch (use) {
                .result => if (container.fnReturnType(name)) |return_type|
                    try self.addDenoted(return_type, depth - 1)
                else
                    false,
                .value => if (container.fieldType(name)) |field_type|
                    try self.addDenoted(field_type, depth - 1)
                else if (container.varDecl(name)) |decl| blk: {
                    if (decl.ast.type_node.unwrap()) |type_node| {
                        break :blk try self.addDenoted(container.file.expr(@intFromEnum(type_node)), depth - 1);
                    }
                    const init = decl.ast.init_node.unwrap() orelse break :blk false;
                    break :blk try self.addValue(container.file.expr(@intFromEnum(init)), depth - 1);
                } else false,
            };
            if (!is_known) return false;
        }
        return found;
    }

    /// Adds the containers that a type expression denotes, without what may wrap the type.
    fn addDenoted(self: *Receivers, type_expr: Expr, depth: u32) Error!bool {
        if (depth == 0 or !self.step()) return false;
        if (type_expr.isWithoutDeclarations() or isOutside(type_expr)) return true;
        if (type_expr.container()) |container| return self.add(container);

        const tree = type_expr.file.tree;
        const index: Ast.Node.Index = @enumFromInt(type_expr.node);
        switch (type_expr.tag()) {
            .identifier => {
                const target = type_expr.aliasInit() orelse return false;
                return self.addValue(target, depth - 1);
            },
            .field_access => {
                const holder, const name_token = type_expr.data().node_and_token;
                const name = types.identifierName(tree, name_token) orelse return false;
                return self.addOfMember(type_expr.at(holder), name, .value, depth - 1);
            },
            .grouped_expression => return self.addDenoted(type_expr.at(type_expr.data().node_and_token[0]), depth - 1),
            .optional_type => return self.addDenoted(type_expr.at(type_expr.data().node), depth - 1),
            .error_union => return self.addDenoted(type_expr.at(type_expr.data().node_and_node[1]), depth - 1),
            .ptr_type, .ptr_type_aligned, .ptr_type_sentinel, .ptr_type_bit_range => {
                const pointer = tree.fullPtrType(index) orelse return false;
                return self.addDenoted(type_expr.at(pointer.ast.child_type), depth - 1);
            },
            .@"orelse", .@"catch" => {
                const value, const other = type_expr.data().node_and_node;
                return try self.addArm(type_expr.at(value), depth) and try self.addArm(type_expr.at(other), depth);
            },
            .@"if", .if_simple => {
                const full = tree.fullIf(index) orelse return false;
                const else_expr = full.ast.else_expr.unwrap() orelse return false;
                return try self.addArm(type_expr.at(full.ast.then_expr), depth) and try self.addArm(type_expr.at(else_expr), depth);
            },
            .@"switch", .switch_comma => {
                for (tree.switchFull(index).ast.cases) |case_node| {
                    const case = tree.fullSwitchCase(case_node) orelse return false;
                    if (!try self.addArm(type_expr.at(case.ast.target_expr), depth)) return false;
                }
                return true;
            },
            .builtin_call_two, .builtin_call_two_comma => {
                const package = type_expr.importPath() orelse return false;
                const location = type_expr.file.location orelse return false;
                const file_indexes = location.packageFiles(package);
                for (file_indexes) |file_index| {
                    const file = location.project.fileAt(file_index) orelse return false;
                    try self.containers.append(self.allocator, .{ .file = file, .node = 0 });
                }
                // The build script gives a package its root, and `root` is the root of the program,
                // so a file with the name can be another one. Only `std` always has its name.
                return file_indexes.len > 0 and std.mem.eql(u8, package, "std");
            },
            else => return false,
        }
    }

    fn addArm(self: *Receivers, arm: Expr, depth: u32) Error!bool {
        const tree = arm.file.tree;
        if (control_flow.neverYieldsValue(tree, arm.node) or type_exprs.isCompileErrorExpr(tree, arm.node)) return true;
        if (isPrimitiveName(arm)) return true;
        return self.addValue(arm, depth - 1);
    }

    fn add(self: *Receivers, container: Container) Error!bool {
        for (self.containers.items) |known| {
            if (known.eql(container)) return true;
        }
        try self.containers.append(self.allocator, container);
        return true;
    }

    fn step(self: *Receivers) bool {
        if (self.steps == 0) return false;
        self.steps -= 1;
        return true;
    }
};

/// True for a part of the standard library, unless it is among the analyzed files.
fn isOutside(expr: Expr) bool {
    if (!expr.isFromOutside()) return false;
    const location = expr.file.location orelse return true;
    return location.packageFiles("std").len == 0;
}

/// `.name` yields a member of the type that the context expects, so it can only name a
/// declaration whose value, or whose result, is an instance of the container that holds it, or a
/// pointer to one. Returns true when the type of the declaration is not known.
/// `decl_node` is the variable or the function that `owner` declares.
pub fn mayBeDeclLiteral(owner: Container, decl_node: u32) bool {
    const file = owner.file;
    const tree = file.tree;
    const node: Ast.Node.Index = @enumFromInt(decl_node);
    var buffer: [1]Ast.Node.Index = undefined;
    const type_expr = if (tree.fullFnProto(&buffer, node)) |proto|
        file.expr(@intFromEnum(proto.ast.return_type.unwrap() orelse return false))
    else blk: {
        const full = tree.fullVarDecl(node) orelse return false;
        if (full.ast.type_node.unwrap()) |type_node| break :blk file.expr(@intFromEnum(type_node));
        const value = file.expr(@intFromEnum(full.ast.init_node.unwrap() orelse return false));
        break :blk value.valueType() orelse return !isPlainValueOrType(value);
    };
    const instance = type_expr.payloadType().pointeeOrSelf();
    if (instance.container()) |container| return container.eql(owner);
    return !(instance.isWithoutDeclarations() or isPrimitiveName(instance) or instance.isFromOutside());
}

/// True for a literal of a number or a string, for a primitive value, and for a type: none of
/// them is an instance of a container.
fn isPlainValueOrType(value: Expr) bool {
    return switch (value.tag()) {
        .number_literal, .char_literal, .string_literal, .multiline_string_literal, .error_value => true,
        .negation, .negation_wrap, .bool_not, .bool_and, .bool_or, .equal_equal, .bang_equal, .less_than, .greater_than, .less_or_equal, .greater_or_equal => true,
        else => isPrimitiveName(value) or value.isTypeValued() or value.container() != null or value.isFromOutside() or value.importPath() != null,
    };
}

/// `void`, `u8`, `true` and the other names that the language defines.
fn isPrimitiveName(expr: Expr) bool {
    if (expr.tag() != .identifier or expr.file.declOf(expr.node) != null) return false;
    return std.zig.primitives.isPrimitive(expr.file.tree.tokenSlice(expr.file.tree.nodeMainToken(@enumFromInt(expr.node))));
}

const Source = @import("../source.zig").Source;

const TestReceiver = struct {
    /// The names of the first member of each container that the receiver of `.probe` can be,
    /// with `...` at the end when these are not all.
    fn expect(code: [:0]const u8, expected: []const u8) !void {
        const allocator = std.testing.allocator;
        var source = Source.init(allocator, "test.zig", code);
        defer source.deinit();
        const file = try source.semantics();
        const receiver = for (file.tree.nodes.items(.tag), 0..) |tag, node| {
            if (tag != .field_access) continue;
            const base, const name_token = file.tree.nodeData(@enumFromInt(node)).node_and_token;
            if (std.mem.eql(u8, file.tree.tokenSlice(name_token), "probe")) break file.expr(@intFromEnum(base));
        } else return error.TestUnexpectedResult;

        var receivers: Receivers = .{ .allocator = allocator };
        defer receivers.deinit();
        const is_complete = try receivers.addAccessed(receiver);

        var actual: std.Io.Writer.Allocating = .init(allocator);
        defer actual.deinit();
        for (receivers.containers.items) |container| {
            var buffer: [2]Ast.Node.Index = undefined;
            const members = container.members(&buffer);
            try actual.writer.print("{s} ", .{file.tree.tokenSlice(file.tree.firstToken(members[0]))});
        }
        if (!is_complete) try actual.writer.writeAll("...");
        try std.testing.expectEqualStrings(expected, actual.written());
    }
};

test "the receivers of an access are every container that the value or type can be" {
    const declarations =
        \\const std = @import("std");
        \\const A = struct { a: u8, b: *B, fn next(_: A) ?B { return null; } };
        \\const B = struct { b: u8, a: ?*const A };
        \\
    ;
    const expect = TestReceiver.expect;
    try expect(declarations ++ "fn f(x: *const A) void { _ = x.probe; }", "a ");
    try expect(declarations ++ "fn f(x: A) void { _ = x.b.a.?.probe; }", "a ");
    try expect(declarations ++ "fn f(x: A) void { const y = x.next().?; _ = y.probe; }", "b ");
    try expect(declarations ++ "fn f(x: A) void { _ = (&x).probe; }", "a ");
    try expect(declarations ++ "fn f(x: []const B) void { for (x) |y| _ = y.probe; }", "b ");
    try expect(declarations ++ "const T = if (x) A else B; fn f() void { _ = T.probe; }", "a b ");
    try expect(declarations ++ "const T = switch (x) { 1 => A, 2 => void, else => @compileError(\"\") }; fn f() void { _ = T.probe; }", "a ");
    try expect(declarations ++ "const T = if (x) A else other(); fn f(t: T) void { _ = t.probe; }", "a ...");
}

test "a receiver of an unknown type is not complete" {
    const declarations = "const std = @import(\"std\");\nconst A = struct { a: u8 };\n";
    const expect = TestReceiver.expect;
    try expect(declarations ++ "fn g(x: A) void { _ = x; } fn f(x: anytype) void { _ = x.probe; }", "...");
    try expect(declarations ++ "fn f(comptime T: type) void { _ = T.probe; }", "...");
    try expect(declarations ++ "fn f(comptime T: type, x: T) void { _ = x.probe; }", "...");
    try expect(declarations ++ "fn f(x: std.ArrayList(A)) void { _ = x.items.probe; }", "...");
    try expect(declarations ++ "fn f(x: std.meta.Child(*A)) void { _ = x.probe; }", "...");
    try expect(declarations ++ "const Child = std.meta.Child; fn f(x: Child(*A)) void { _ = x.probe; }", "...");
    try expect(declarations ++ "const Map = std.EnumArray(E, A); fn f(x: Map.Value) void { _ = x.probe; }", "...");
    try expect(declarations ++ "fn f() void { comptime var T = A; T = u8; _ = T.probe; }", "...");
    try expect(declarations ++ "const root = @import(\"root\"); fn f() void { _ = root.probe; }", "...");
    try expect(declarations ++ "fn f(x: ?A) void { switch (x) { .a => |y| _ = y.probe } }", "...");
}

test "a decl literal can name a declaration unless its type is known to be another one" {
    const code: [:0]const u8 =
        \\const S = @This();
        \\x: u32,
        \\const Result = error{Bad}!S;
        \\fn yes1() *S {}
        \\fn yes2() Result {}
        \\const yes3 = yes1;
        \\const yes4 = if (a) S{ .x = 1 } else S{ .x = 2 };
        \\const yes5: S = undefined;
        \\fn no1() void {}
        \\fn no2() []const S {}
        \\const no3 = 1;
        \\const no4 = struct {};
        \\const no5 = true;
        \\const no6 = @import("other.zig");
        \\const no7: enum { a } = .a;
    ;
    var source = Source.init(std.testing.allocator, "test.zig", code);
    defer source.deinit();
    const file = try source.semantics();
    const owner: Container = .{ .file = file, .node = 0 };
    for (file.tree.rootDecls()) |decl| {
        const name = file.tree.tokenSlice(file.tree.firstToken(decl) + 1);
        const is_yes = std.mem.startsWith(u8, name, "yes");
        if (!is_yes and !std.mem.startsWith(u8, name, "no")) continue;
        errdefer std.debug.print("{s}\n", .{name});
        try std.testing.expectEqual(is_yes, mayBeDeclLiteral(owner, @intFromEnum(decl)));
    }
}

test "a receiver from outside of the project has no container" {
    const declarations = "const std = @import(\"std\");\nconst c = @cImport({});\n";
    const expect = TestReceiver.expect;
    try expect(declarations ++ "fn f() void { _ = std.mem.probe; }", "");
    try expect(declarations ++ "fn f() void { _ = c.probe; }", "");
    try expect(declarations ++ "fn f(x: *std.ArrayList(u8)) void { _ = x.probe; }", "");
    try expect(declarations ++ "fn f(x: []const u8) void { _ = x[1..].probe; }", "");
    try expect(declarations ++ "fn f(x: [4]u8) void { _ = x.probe; }", "");
}
