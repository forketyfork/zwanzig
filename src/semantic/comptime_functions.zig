//! The functions of a file that only the compiler runs. A `const` in the body of one is static
//! memory, as is any value that is known at compile time.
//!
//! A function counts when no other file can use it, and each use of it in the file is a call that
//! is evaluated at compile time: in the initializer or type of a container member, under
//! `comptime`, in a type or an array length, or in the body of a function that counts too.

const std = @import("std");
const type_exprs = @import("../analysis/type_exprs.zig");
const types = @import("types.zig");

const Ast = std.zig.Ast;
const File = types.File;
const Error = std.mem.Allocator.Error;

pub const ComptimeFunctions = struct {
    /// The `fn_decl` nodes.
    nodes: std.AutoHashMapUnmanaged(u32, void) = .empty,

    pub fn init(allocator: std.mem.Allocator, file: *const File) Error!ComptimeFunctions {
        var arena = std.heap.ArenaAllocator.init(allocator);
        defer arena.deinit();
        var finder: Finder = .{ .arena = arena.allocator(), .file = file };
        var self: ComptimeFunctions = .{};
        errdefer self.deinit(allocator);
        try finder.find(allocator, &self.nodes);
        return self;
    }

    pub fn deinit(self: *ComptimeFunctions, allocator: std.mem.Allocator) void {
        self.nodes.deinit(allocator);
    }

    pub fn contains(self: *const ComptimeFunctions, fn_node: u32) bool {
        return self.nodes.contains(fn_node);
    }
};

/// What runs the code at a token.
const Runner = union(enum) {
    compiler,
    /// The body of a test, or of a function that has no name.
    program,
    /// The `fn_decl` whose body it is.
    function: u32,
};

const Function = struct {
    /// It can run at run time.
    is_runtime: bool = false,
    is_called_by_compiler: bool = false,
    callees: std.ArrayList(*Function) = .empty,
};

const Finder = struct {
    arena: std.mem.Allocator,
    file: *const File,
    functions: std.AutoHashMapUnmanaged(u32, *Function) = .empty,
    /// For each name, a function that stands for all functions of the name: it calls them.
    by_name: std.StringHashMapUnmanaged(*Function) = .empty,
    /// By token; the innermost body or expression that holds it decides.
    runners: []Runner = &.{},

    fn find(self: *Finder, allocator: std.mem.Allocator, found: *std.AutoHashMapUnmanaged(u32, void)) Error!void {
        const tree = self.file.tree;
        try self.collectFunctions();
        if (self.functions.count() == 0) return;
        try self.collectRunners();

        const callees = try self.arena.alloc(bool, tree.nodes.len);
        @memset(callees, false);
        for (tree.nodes.items(.tag), 0..) |tag, i| {
            switch (tag) {
                .call, .call_comma, .call_one, .call_one_comma => {},
                else => continue,
            }
            var buffer: [1]Ast.Node.Index = undefined;
            const call = tree.fullCall(&buffer, @enumFromInt(i)) orelse continue;
            callees[@intFromEnum(call.ast.fn_expr)] = true;
        }
        for (tree.nodes.items(.tag), 0..) |tag, i| {
            const node: Ast.Node.Index = @enumFromInt(i);
            switch (tag) {
                .identifier => {
                    const decl = self.file.declOf(@intCast(i)) orelse continue;
                    if (decl.kind != .container_fn) continue;
                    try self.addUse(self.functions.get(decl.node) orelse continue, tree.nodeMainToken(node), callees[i]);
                },
                // The container is not looked at: a use of another function of the same name makes
                // the answer "no" at worst.
                .field_access => try self.addNamedUse(tree.nodeData(node).node_and_token[1], callees[i]),
                .enum_literal => try self.addNamedUse(tree.nodeMainToken(node), callees[i]),
                .builtin_call_two, .builtin_call_two_comma => try self.addFieldBuiltin(node, callees[i]),
                // `const run = @field(@This(), name);`
                .global_var_decl, .local_var_decl, .aligned_var_decl, .simple_var_decl => {
                    const init_node = (tree.fullVarDecl(node) orelse continue).ast.init_node.unwrap() orelse continue;
                    try self.addFieldBuiltin(init_node, true);
                },
                else => {},
            }
        }

        var compiler: std.ArrayList(*Function) = .empty;
        var iter = self.functions.valueIterator();
        while (iter.next()) |function| {
            if (function.*.is_called_by_compiler) try compiler.append(self.arena, function.*);
        }
        var names = self.by_name.valueIterator();
        while (names.next()) |named| {
            if (named.*.is_called_by_compiler) try compiler.append(self.arena, named.*);
        }
        while (compiler.pop()) |caller| for (caller.callees.items) |callee| {
            if (callee.is_called_by_compiler) continue;
            callee.is_called_by_compiler = true;
            try compiler.append(self.arena, callee);
        };

        var runtime: std.ArrayList(*Function) = .empty;
        iter = self.functions.valueIterator();
        while (iter.next()) |function| {
            // Nothing tells how a function runs that nobody calls.
            if (!function.*.is_called_by_compiler) function.*.is_runtime = true;
            if (function.*.is_runtime) try runtime.append(self.arena, function.*);
        }
        names = self.by_name.valueIterator();
        while (names.next()) |named| {
            if (named.*.is_runtime) try runtime.append(self.arena, named.*);
        }
        while (runtime.pop()) |caller| for (caller.callees.items) |callee| {
            if (callee.is_runtime) continue;
            callee.is_runtime = true;
            try runtime.append(self.arena, callee);
        };
        var entries = self.functions.iterator();
        while (entries.next()) |entry| {
            const function = entry.value_ptr.*;
            if (function.is_called_by_compiler and !function.is_runtime) try found.put(allocator, entry.key_ptr.*, {});
        }
    }

    fn collectFunctions(self: *Finder) Error!void {
        const tree = self.file.tree;
        for (tree.nodes.items(.tag), 0..) |tag, i| {
            if (tag != .fn_decl) continue;
            var buffer: [1]Ast.Node.Index = undefined;
            const proto = tree.fullFnProto(&buffer, @enumFromInt(i)) orelse continue;
            const name = types.identifierName(tree, proto.name_token orelse continue);
            const is_exported = if (proto.extern_export_inline_token) |token| tree.tokenTag(token) != .keyword_inline else false;
            const function = try self.arena.create(Function);
            // A name with escape sequences cannot be compared, so its uses are not known.
            function.* = .{ .is_runtime = proto.visib_token != null or is_exported or name == null };
            try self.functions.put(self.arena, @intCast(i), function);
            const named = try self.by_name.getOrPut(self.arena, name orelse continue);
            if (!named.found_existing) {
                named.value_ptr.* = try self.arena.create(Function);
                named.value_ptr.*.* = .{};
            }
            try named.value_ptr.*.callees.append(self.arena, function);
        }
    }

    const Range = struct {
        first: Ast.TokenIndex,
        last: Ast.TokenIndex,
        runner: Runner,

        fn isOutside(_: void, a: Range, b: Range) bool {
            return if (a.first == b.first) a.last > b.last else a.first < b.first;
        }
    };

    fn collectRunners(self: *Finder) Error!void {
        const tree = self.file.tree;
        var ranges: std.ArrayList(Range) = .empty;
        for (tree.nodes.items(.tag), 0..) |tag, i| {
            const node: Ast.Node.Index = @enumFromInt(i);
            switch (tag) {
                .fn_decl => try self.addRange(&ranges, tree.nodeData(node).node_and_node[1], .{ .function = @intCast(i) }),
                .test_decl => try self.addRange(&ranges, tree.nodeData(node).opt_token_and_node[1], .program),
                .@"comptime" => try self.addRange(&ranges, node, .compiler),
                .array_type, .array_type_sentinel => {
                    const array = tree.fullArrayType(node) orelse continue;
                    try self.addRange(&ranges, array.ast.elem_count, .compiler);
                },
                .global_var_decl, .local_var_decl, .aligned_var_decl, .simple_var_decl => {
                    const decl = tree.fullVarDecl(node) orelse continue;
                    if (decl.ast.type_node.unwrap()) |type_node| try self.addRange(&ranges, type_node, .compiler);
                    if (decl.comptime_token == null) continue;
                    if (decl.ast.init_node.unwrap()) |init_node| try self.addRange(&ranges, init_node, .compiler);
                },
                .builtin_call_two, .builtin_call_two_comma => {
                    const name = type_exprs.builtinCallName(tree, @intCast(i)) orelse continue;
                    if (std.mem.eql(u8, name, "@Vector")) try self.addRange(&ranges, node, .compiler);
                },
                // The members of a container that a function declares.
                else => if (types.isContainerTag(tag)) try self.addRange(&ranges, node, .compiler),
            }
        }
        std.mem.sort(Range, ranges.items, {}, Range.isOutside);

        self.runners = try self.arena.alloc(Runner, tree.tokens.len);
        @memset(self.runners, .compiler);
        // An inner range comes after the ones around it.
        for (ranges.items) |range| @memset(self.runners[range.first .. range.last + 1], range.runner);
    }

    fn addRange(self: *Finder, ranges: *std.ArrayList(Range), node: Ast.Node.Index, runner: Runner) Error!void {
        const tree = self.file.tree;
        try ranges.append(self.arena, .{ .first = tree.firstToken(node), .last = tree.lastToken(node), .runner = runner });
    }

    fn addUse(self: *Finder, function: *Function, token: Ast.TokenIndex, is_call: bool) Error!void {
        // The value of the function can be called from anywhere.
        if (!is_call) {
            function.is_runtime = true;
            return;
        }
        switch (self.runners[token]) {
            .compiler => function.is_called_by_compiler = true,
            .program => function.is_runtime = true,
            .function => |caller| if (self.functions.get(caller)) |known| {
                try known.callees.append(self.arena, function);
            } else {
                function.is_runtime = true;
            },
        }
    }

    fn addNamedUse(self: *Finder, name_token: Ast.TokenIndex, is_call: bool) Error!void {
        const name = types.identifierName(self.file.tree, name_token) orelse return;
        const named = self.by_name.get(name) orelse return;
        try self.addUse(named, name_token, is_call);
    }

    /// `@field(Table, "make")` gives the function as a value. When its name is computed, a
    /// call of the result, or of a variable that keeps it, can run any function.
    fn addFieldBuiltin(self: *Finder, node: Ast.Node.Index, is_called: bool) Error!void {
        const tree = self.file.tree;
        const name = type_exprs.builtinCallName(tree, @intFromEnum(node)) orelse return;
        if (!std.mem.eql(u8, name, "@field")) return;
        var buffer: [2]Ast.Node.Index = undefined;
        const params = tree.builtinCallParams(&buffer, node) orelse return;
        if (params.len != 2) return;
        if (tree.nodeTag(params[1]) != .string_literal) {
            if (!is_called) return;
            var iter = self.functions.valueIterator();
            while (iter.next()) |function| function.*.is_runtime = true;
            return;
        }
        const literal = tree.tokenSlice(tree.nodeMainToken(params[1]));
        const named = self.by_name.get(literal[1 .. literal.len - 1]) orelse return;
        named.is_runtime = true;
    }
};

test "a function is one of compile time when the compiler alone calls it" {
    const code =
        \\const table = direct();
        \\fn direct() u8 { return 1; }
        \\fn runtime() u8 { return direct2(); }
        \\const both = direct2();
        \\fn direct2() u8 { return 1; }
        \\const from_ping = ping(3);
        \\fn ping(n: u8) u8 { return if (n == 0) 1 else pong(n - 1); }
        \\fn pong(n: u8) u8 { return if (n == 0) 1 else ping(n - 1); }
        \\const from_tick = tick(3);
        \\fn tick(n: u8) u8 { return if (n == 0) 1 else tock(n - 1); }
        \\fn tock(n: u8) u8 { return if (n == 0) 1 else tick(n - 1); }
        \\pub fn usesTick() u8 { return tick(1); }
        \\fn alone(n: u8) u8 { return alone(n); }
        \\fn length() u8 { return 1; }
        \\fn types() void { var a: [length()]u8 = undefined; _ = &a; }
        \\const from_field = named();
        \\fn named() u8 { return 1; }
        \\fn useField() void { _ = @field(@This(), "named")(); }
        \\const from_method = inMethod();
        \\fn inMethod() u8 { return 1; }
        \\fn local() void { var x: struct { fn get() u8 { return inMethod(); } } = .{}; _ = &x; }
        \\const from_inline = inlined();
        \\inline fn inlined() u8 { return 1; }
        \\test { _ = tested(); }
        \\const from_tested = tested();
        \\fn tested() u8 { return 1; }
    ;
    const allocator = std.testing.allocator;
    var source = @import("../source.zig").Source.init(allocator, "test.zig", code);
    defer source.deinit();
    const file = try source.semantics();
    var functions = try ComptimeFunctions.init(allocator, file);
    defer functions.deinit(allocator);

    const expected = [_][]const u8{ "direct", "ping", "pong", "length", "inlined" };
    var count: usize = 0;
    for (0..file.bindings.declCount()) |index| {
        const decl = file.bindings.decl(@enumFromInt(index));
        if (decl.kind != .container_fn) continue;
        const name = file.tree.tokenSlice(decl.name_token);
        errdefer std.debug.print("function: {s}\n", .{name});
        const is_expected = for (expected) |candidate| {
            if (std.mem.eql(u8, name, candidate)) break true;
        } else false;
        try std.testing.expectEqual(is_expected, functions.contains(decl.node));
        if (is_expected) count += 1;
    }
    try std.testing.expectEqual(expected.len, count);
}
