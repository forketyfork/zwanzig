//! What a function gives back of its own parameters, read from the body of the function: `buf`
//! for `return buf[0..n];`, or what `self.items` holds for `return self.items;`. A caller that
//! knows where an argument points then knows where the result points.
//!
//! Only a function whose body is analyzed has an answer. A result that the body does not trace
//! to a parameter is left out, so a missing entry means "unknown".

const std = @import("std");
const ast_walk = @import("../ast_walk.zig");
const type_exprs = @import("../analysis/type_exprs.zig");
const call_utils = @import("../analysis/call_utils.zig");
const allocated_name = @import("origins.zig").allocated_name;
const std_models = @import("std_models.zig");
const types = @import("types.zig");
const views = @import("views.zig");

const Ast = std.zig.Ast;
const Expr = types.Expr;
const Error = std.mem.Allocator.Error;

pub const ReturnedParam = struct {
    /// Position among the parameters that the function declares.
    index: u32,
    /// The fields between the parameter and the returned value: empty for the parameter itself,
    /// `{"items"}` for `return self.items;`. For a pointer parameter these are fields of the
    /// pointee. The last one is `allocated_name` for memory that the function gets from an
    /// allocator: `{"gpa", allocated_name}` for `return self.gpa.create(T);`.
    fields: Fields = .{},
    /// The fields of the result that hold it: empty when the result is the value itself,
    /// `{"items"}` for `return .{ .items = buf };`.
    into: Fields = .{},
    /// The declared type of the parameter is a pointer or a slice.
    is_indirect: bool,

    fn eql(self: ReturnedParam, other: ReturnedParam) bool {
        return self.index == other.index and self.fields.eql(other.fields) and self.into.eql(other.into);
    }
};

pub const Fields = struct {
    names: [max_len][]const u8 = undefined,
    len: u8 = 0,

    const max_len = 4;

    pub fn slice(self: *const Fields) []const []const u8 {
        return self.names[0..self.len];
    }

    fn eql(self: Fields, other: Fields) bool {
        if (self.len != other.len) return false;
        for (self.slice(), other.slice()) |a, b| {
            if (!std.mem.eql(u8, a, b)) return false;
        }
        return true;
    }

    /// The names below the field `name`, or null when `self` leads into another field. No names
    /// at all mean the whole value, and so any field of it.
    pub fn below(self: Fields, name: []const u8) ?Fields {
        if (self.len == 0) return self;
        if (!std.mem.eql(u8, self.names[0], name)) return null;
        var rest: Fields = .{};
        for (self.slice()[1..]) |next| _ = rest.append(next);
        return rest;
    }

    fn append(self: *Fields, name: []const u8) bool {
        if (self.len == max_len) return false;
        self.names[self.len] = name;
        self.len += 1;
        return true;
    }
};

/// The parameters that `callee` may return, on any path. `call_depth` bounds the functions that
/// are followed from its body. The names in the result belong to the sources of the callee.
pub fn returnedParams(allocator: std.mem.Allocator, callee: types.Callee, call_depth: u32) Error![]const ReturnedParam {
    var found: std.ArrayList(ReturnedParam) = .empty;
    errdefer found.deinit(allocator);
    var body: Body = .{
        .allocator = allocator,
        .file = callee.function.file,
        .fn_node = callee.function.node,
        .call_depth = call_depth,
        .found = &found,
    };
    try body.collect();
    return found.toOwnedSlice(allocator);
}

const Body = struct {
    allocator: std.mem.Allocator,
    file: *const types.File,
    fn_node: u32,
    call_depth: u32,
    found: *std.ArrayList(ReturnedParam),
    /// The fields of the result that the visited expression is the value of.
    into: Fields = .{},

    fn collect(self: *Body) Error!void {
        const tree = self.file.tree;
        const fn_index: Ast.Node.Index = @enumFromInt(self.fn_node);
        if (tree.nodeTag(fn_index) != .fn_decl) return;
        var buffer: [1]Ast.Node.Index = undefined;
        const proto = tree.fullFnProto(&buffer, fn_index) orelse return;
        const return_type = self.file.expr(@intFromEnum(proto.ast.return_type.unwrap() orelse return));
        if (return_type.shape() == .pointer_free) return;
        try visitReturns(tree, @intFromEnum(tree.nodeData(fn_index).node_and_node[1]), self);
    }

    /// Visits the `return` statements of the function without those of the functions nested in it.
    fn visitReturns(tree: *const Ast, node: u32, self: *Body) Error!void {
        if (node == 0) return;
        switch (tree.nodeTag(@enumFromInt(node))) {
            .fn_decl, .test_decl => return,
            .@"return" => {
                const value = tree.nodeData(@enumFromInt(node)).opt_node.unwrap() orelse return;
                return self.addValue(self.file.expr(@intFromEnum(value)), types.max_depth);
            },
            else => {},
        }
        try ast_walk.walkChildren(Body, tree, node, self, visitReturns);
    }

    fn add(self: *Body, param: ReturnedParam) Error!void {
        var returned = param;
        returned.into = self.into;
        // Deeper fields are folded into the last one that is told apart.
        for (param.into.slice()) |name| if (!returned.into.append(name)) break;
        for (self.found.items) |known| {
            if (known.eql(returned)) return;
        }
        try self.found.append(self.allocator, returned);
    }

    /// Adds the parameters that the pointers in the value of `expr` come from. `links` bounds
    /// the chain of local constants, which may be cyclic in code that does not compile.
    fn addValue(self: *Body, expr: Expr, links: u32) Error!void {
        const tree = expr.file.tree;
        if (expr.isPointerFreeRead()) return;

        switch (expr.tag()) {
            .identifier => {
                if (self.paramPath(expr)) |returned| return self.add(returned);
                if (links == 0) return;
                if (self.localInit(expr)) |init| return self.addValue(init, links - 1);
            },
            .field_access => {
                if (self.paramPath(expr)) |returned| return self.add(returned);
                const base = expr.at(expr.data().node_and_token[0]);
                // A field of a value made here, such as `wrap(buf).items`. What a field of a
                // local or of other storage holds is not followed.
                if (types.storageRoot(tree, base.node) == null) return self.addField(base, expr, links);
            },
            .grouped_expression, .unwrap_optional => return self.addValue(expr.at(expr.data().node_and_token[0]), links),
            .@"try" => return self.addValue(expr.at(expr.data().node), links),
            .@"catch", .@"orelse" => {
                const value, const other = expr.data().node_and_node;
                try self.addValue(expr.at(value), links);
                try self.addValue(expr.at(other), links);
            },
            .@"if", .if_simple => {
                const full = tree.fullIf(@enumFromInt(expr.node)) orelse return;
                try self.addValue(expr.at(full.ast.then_expr), links);
                if (full.ast.else_expr.unwrap()) |else_expr| try self.addValue(expr.at(else_expr), links);
            },
            .@"switch", .switch_comma => {
                for (tree.switchFull(@enumFromInt(expr.node)).ast.cases) |case_node| {
                    const case = tree.fullSwitchCase(case_node) orelse continue;
                    try self.addValue(expr.at(case.ast.target_expr), links);
                }
            },
            .address_of => return self.addAddress(expr.at(expr.data().node), links),
            .slice, .slice_open, .slice_sentinel => {
                const slice = tree.fullSlice(@enumFromInt(expr.node)) orelse return;
                return self.addReached(expr.at(slice.ast.sliced), links);
            },
            .builtin_call, .builtin_call_comma, .builtin_call_two, .builtin_call_two_comma => {
                if (castOperand(expr)) |operand| return self.addValue(operand, links);
            },
            .call, .call_comma, .call_one, .call_one_comma => return self.addCall(expr, links),
            else => {
                var buffer: [2]Ast.Node.Index = undefined;
                if (tree.fullStructInit(&buffer, @enumFromInt(expr.node))) |init| {
                    const outer = self.into;
                    defer self.into = outer;
                    for (init.ast.fields) |field| {
                        self.into = outer;
                        if (types.structInitFieldNameToken(tree, @intFromEnum(field))) |token| {
                            if (types.identifierName(tree, token)) |name| _ = self.into.append(name);
                        }
                        try self.addValue(expr.at(field), links);
                    }
                } else if (tree.fullArrayInit(&buffer, @enumFromInt(expr.node))) |init| {
                    for (init.ast.elements) |element| try self.addValue(expr.at(element), links);
                }
            },
        }
    }

    /// Adds what the field that `access` reads holds in the value of `base`.
    fn addField(self: *Body, base: Expr, access: Expr, links: u32) Error!void {
        const name = types.identifierName(access.file.tree, access.data().node_and_token[1]) orelse return;
        var held: std.ArrayList(ReturnedParam) = .empty;
        defer held.deinit(self.allocator);
        var inner = self.*;
        inner.found = &held;
        inner.into = .{};
        try inner.addValue(base, links);
        for (held.items) |param| {
            var returned = param;
            returned.into = param.into.below(name) orelse continue;
            try self.add(returned);
        }
    }

    /// Adds the parameters that `&expr` points into. The parameters and locals themselves live
    /// in the frame of this function, which is the concern of its own analysis.
    fn addAddress(self: *Body, expr: Expr, links: u32) Error!void {
        switch (expr.tag()) {
            .grouped_expression => return self.addAddress(expr.at(expr.data().node_and_token[0]), links),
            .deref => return self.addValue(expr.at(expr.data().node), links),
            .field_access => return self.addReached(expr.at(expr.data().node_and_token[0]), links),
            .array_access => return self.addReached(expr.at(expr.data().node_and_node[0]), links),
            else => {},
        }
    }

    /// Adds the parameters whose memory holds the fields or elements of `expr`: the pointer
    /// itself for `buf: []u8`, the storage around it for `self.buf` that is an array.
    fn addReached(self: *Body, expr: Expr, links: u32) Error!void {
        const declared = expr.declaredType() orelse {
            // The type of `anytype` or of `const text = buf[0..n];` does not tell; both are
            // more often a pointer than a value.
            if (expr.tag() == .identifier) return self.addValue(expr, links);
            return;
        };
        switch (declared.shape()) {
            .pointer, .slice => return self.addValue(expr, links),
            .pointer_free, .other => {},
        }
        if (declared.isArrayType() or declared.container() != null) return self.addAddress(expr, links);
    }

    fn addCall(self: *Body, call: Expr, links: u32) Error!void {
        if (views.stdView(call)) |view| {
            for (view.param_indices) |index| {
                const arg = call_utils.callParam(call.file.tree, call.node, index) orelse continue;
                try self.addValue(call.at(arg), links);
            }
            return;
        }
        if (std_models.resultParts(call, null)) |parts| return self.addParts(call, parts, links);
        if (self.call_depth == 0) return;
        const callee = call.callee() orelse return;
        const inner = try returnedParams(self.allocator, callee, self.call_depth - 1);
        defer self.allocator.free(inner);
        const outer = self.into;
        defer self.into = outer;
        for (inner) |returned| {
            self.into = outer;
            for (returned.into.slice()) |name| if (!self.into.append(name)) break;
            const arg = callee.argument(call, returned.index) orelse continue;
            if (returned.fields.len == 0) {
                if (callee.isReceiver(returned.index) and returned.is_indirect and !arg.isIndirect()) {
                    try self.addAddress(arg, links);
                } else {
                    try self.addValue(arg, links);
                }
                continue;
            }
            const storage = if (arg.tag() == .address_of) arg.at(arg.data().node) else arg;
            var path = self.paramPath(storage) orelse continue;
            for (returned.fields.slice()) |name| {
                if (!path.fields.append(name)) break;
            } else try self.add(path);
        }
    }

    /// Adds what the result of a modeled call of the standard library holds.
    fn addParts(self: *Body, call: Expr, parts: []const std_models.Part, links: u32) Error!void {
        const outer = self.into;
        defer self.into = outer;
        for (parts) |part| {
            self.into = outer;
            const operand = part.from.of(call) orelse continue;
            for (part.into) |name| {
                if (!self.into.append(name)) break;
            } else try self.addPart(part, operand, links);
        }
    }

    fn addPart(self: *Body, part: std_models.Part, operand: Expr, links: u32) Error!void {
        switch (part.what) {
            .value => try self.addValue(operand, links),
            .address => if (operand.isIndirect()) try self.addValue(operand, links) else try self.addAddress(operand, links),
            .memory, .pointer_into_memory => try self.addMemory(operand, links),
            // What the elements of a container of the caller hold is not told by its address.
            .elements => {},
        }
    }

    /// Adds the parameters whose memory the allocator `allocator` hands out.
    fn addMemory(self: *Body, allocator: Expr, links: u32) Error!void {
        switch (allocator.tag()) {
            .grouped_expression => return self.addMemory(allocator.at(allocator.data().node_and_token[0]), links),
            .identifier => if (self.paramPath(allocator) == null and links > 0) {
                return self.addMemory(self.localInit(allocator) orelse return, links - 1);
            },
            .call, .call_comma, .call_one, .call_one_comma => if (std_models.resultParts(allocator, null)) |parts| {
                for (parts) |part| {
                    if (part.into.len == 0 or !std.mem.eql(u8, part.into[0], allocated_name)) continue;
                    try self.addPart(part, part.from.of(allocator) orelse continue, links);
                }
                return;
            },
            else => {},
        }
        var held: std.ArrayList(ReturnedParam) = .empty;
        defer held.deinit(self.allocator);
        var inner = self.*;
        inner.found = &held;
        inner.into = .{};
        try inner.addValue(allocator, links);
        for (held.items) |param| {
            var returned = param;
            if (param.into.len == 0) {
                // The allocator is what the parameter holds.
                if (!returned.fields.append(allocated_name)) continue;
            } else {
                returned.into = param.into.below(allocated_name) orelse continue;
            }
            try self.add(returned);
        }
    }

    /// The parameter that a chain of field accesses starts at, with the fields of the chain.
    fn paramPath(self: *const Body, expr: Expr) ?ReturnedParam {
        switch (expr.tag()) {
            .identifier => {
                const decl = expr.file.declOf(expr.node) orelse return null;
                if (decl.kind != .param or decl.node != self.fn_node) return null;
                return self.paramAt(decl.name_token);
            },
            .grouped_expression => return self.paramPath(expr.at(expr.data().node_and_token[0])),
            .deref => return self.paramPath(expr.at(expr.data().node)),
            .field_access => {
                const base, const name_token = expr.data().node_and_token;
                var path = self.paramPath(expr.at(base)) orelse return null;
                const name = types.identifierName(expr.file.tree, name_token) orelse return null;
                // `ptr` of a slice points where the slice does.
                if (std.mem.eql(u8, name, "ptr") and isSlice(expr.at(base))) return path;
                // `self.request.state` reads through a second pointer. The caller knows where
                // `request` points, not what the memory there holds.
                if (path.fields.len > 0 and expr.at(base).isIndirect()) return null;
                return if (path.fields.append(name)) path else null;
            },
            else => return null,
        }
    }

    fn paramAt(self: *const Body, name_token: Ast.TokenIndex) ?ReturnedParam {
        const tree = self.file.tree;
        var buffer: [1]Ast.Node.Index = undefined;
        const proto = tree.fullFnProto(&buffer, @enumFromInt(self.fn_node)) orelse return null;
        var params = proto.iterate(tree);
        var index: u32 = 0;
        while (params.next()) |param| : (index += 1) {
            if (param.name_token != name_token) continue;
            const is_indirect = if (param.type_expr) |type_node|
                switch (self.file.expr(@intFromEnum(type_node)).payloadType().shape()) {
                    .pointer, .slice => true,
                    .pointer_free, .other => false,
                }
            else
                false;
            return .{ .index = index, .is_indirect = is_indirect };
        }
        return null;
    }

    fn localInit(self: *const Body, ident: Expr) ?Expr {
        if (!ident.file.isLocalOf(ident.node, self.fn_node)) return null;
        const decl = ident.file.varDeclOf(ident.node) orelse return null;
        const value = ident.at(decl.ast.init_node.unwrap() orelse return null);
        // A `var` may hold something else by the time it is returned, but an allocator is a `var`
        // because its methods change it.
        return if (ident.file.isConst(decl) or std_models.isSetUpOnce(ident)) value else null;
    }
};

fn isSlice(expr: Expr) bool {
    const declared = expr.declaredType() orelse return false;
    return declared.shape() == .slice;
}

/// The pointer operand of a cast that keeps where the pointer points.
fn castOperand(expr: Expr) ?Expr {
    const tree = expr.file.tree;
    const name = type_exprs.builtinCallName(tree, expr.node) orelse return null;
    var buffer: [2]Ast.Node.Index = undefined;
    const params = tree.builtinCallParams(&buffer, @enumFromInt(expr.node)) orelse return null;
    if (std.mem.eql(u8, name, "@as")) return if (params.len == 2) expr.at(params[1]) else null;
    for ([_][]const u8{ "@ptrCast", "@alignCast", "@constCast" }) |cast| {
        if (std.mem.eql(u8, name, cast)) return if (params.len == 1) expr.at(params[0]) else null;
    }
    return null;
}

fn shownName(name: []const u8) []const u8 {
    return if (std.mem.eql(u8, name, allocated_name)) "MEMORY" else name;
}

/// Checks what the function `f` of `code` returns, written as `0`, `0.items`, or
/// `0>data` for the parameter in the field `data` of the result. `MEMORY` is the memory that an
/// allocator hands out.
fn expectReturned(code: [:0]const u8, expected: []const []const u8) !void {
    const allocator = std.testing.allocator;
    var source = @import("../source.zig").Source.init(allocator, "test.zig", code);
    defer source.deinit();
    const file = try source.semantics();
    const function = (types.Container{ .file = file, .node = 0 }).function("f") orelse return error.TestUnexpectedResult;
    const returned = try returnedParams(allocator, .{ .function = function, .receiver = null }, 2);
    defer allocator.free(returned);

    var actual: std.Io.Writer.Allocating = .init(allocator);
    defer actual.deinit();
    for (returned) |param| {
        try actual.writer.print("{d}", .{param.index});
        for (param.fields.slice()) |name| try actual.writer.print(".{s}", .{shownName(name)});
        for (param.into.slice(), 0..) |name, i| try actual.writer.print("{s}{s}", .{ if (i == 0) ">" else ".", shownName(name) });
        try actual.writer.writeAll(" ");
    }
    var wanted: std.Io.Writer.Allocating = .init(allocator);
    defer wanted.deinit();
    for (expected) |entry| try wanted.writer.print("{s} ", .{entry});
    try std.testing.expectEqualStrings(wanted.written(), actual.written());
}

test "returnedParams: a parameter, a part of it and a constant made of it" {
    try expectReturned("fn f(a: u8, buf: []u8) []u8 { buf[0] = a; return buf[0..2]; }", &.{"1"});
    try expectReturned("fn f(buf: *[4]u8) *u8 { return &buf[1]; }", &.{"0"});
    try expectReturned("fn f(buf: []u8) []u8 { const head = buf[0..2]; return head; }", &.{"0"});
    try expectReturned("fn f(buf: anytype) []u8 { return buf[0..2]; }", &.{"0"});
}

test "returnedParams: every return and every arm counts once" {
    try expectReturned(
        "fn f(a: []u8, b: []u8, c: bool) []u8 { if (c) return a; if (!c) return a[1..]; return if (c) b else a; }",
        &.{ "0", "1" },
    );
}

test "returnedParams: a field behind a pointer is not the pointer" {
    const holder = "const H = struct { items: []u8, buf: [4]u8, len: usize };\n";
    try expectReturned(holder ++ "fn f(h: *H) []u8 { return h.items; }", &.{"0.items"});
    try expectReturned(holder ++ "fn f(h: *H) []u8 { return h.items[0..1]; }", &.{"0.items"});
    try expectReturned(holder ++ "fn f(h: *H) []u8 { return h.buf[0..1]; }", &.{"0"});
    try expectReturned(holder ++ "fn f(h: *H) *usize { return &h.len; }", &.{"0"});
}

test "returnedParams: a field behind a second pointer is unknown" {
    const types_code = "const R = struct { err: ?E, name: []u8 };\nconst S = struct { r: *R };\n";
    try expectReturned(types_code ++ "fn f(s: *S) []u8 { return s.r.name; }", &.{});
    try expectReturned(types_code ++ "fn f(s: *S) *R { return s.r; }", &.{"0.r"});
}

test "returnedParams: the field of the result that holds the parameter" {
    const pair =
        \\const P = struct { a: []u8, b: []u8 };
        \\fn make(x: []u8, y: []u8) P { return .{ .a = x, .b = y }; }
        \\
    ;
    try expectReturned(pair ++ "fn f(x: []u8, y: []u8) P { const p: P = .{ .a = x, .b = y }; return p; }", &.{ "0>a", "1>b" });
    try expectReturned(pair ++ "fn f(x: []u8, y: []u8) P { return make(y, x); }", &.{ "1>a", "0>b" });
    try expectReturned(pair ++ "fn f(x: []u8, y: []u8) []u8 { return make(x, y).b; }", &.{"1"});
    try expectReturned(pair ++ "fn f(x: []u8) Q { return .{ .p = make(x, x) }; }", &.{ "0>p.a", "0>p.b" });
}

test "returnedParams: scalars, copies and the frame of the function are not parameters" {
    try expectReturned("fn f(buf: []u8) usize { return buf.len; }", &.{});
    try expectReturned("fn f(gpa: A, buf: []u8) ![]u8 { return gpa.dupe(u8, buf); }", &.{});
    try expectReturned("fn f(buf: [4]u8) []const u8 { return buf[0..]; }", &.{});
    try expectReturned("fn f(buf: []u8) []const u8 { const I = struct { fn g(b: []u8) []u8 { return b; } }; _ = I; _ = buf; return \"\"; }", &.{});
}

test "returnedParams: the declared return type decides whether anything can be returned" {
    const code = "const M = enum { a, b };\nconst S = struct { m: M, n: ?u32 };\n";
    try expectReturned(code ++ "fn f(p: anytype) M { return p.m; }", &.{});
    try expectReturned(code ++ "fn f(p: anytype) !?S { return p.s; }", &.{});
    try expectReturned(code ++ "fn f(p: anytype) Unknown { return p.s; }", &.{"0.s"});
    try expectReturned("fn f(buf: []u8) [*]u8 { return buf.ptr; }", &.{"0"});
    try expectReturned("const H = struct { items: []u8 };\nfn f(h: *H) [*]u8 { return h.items.ptr; }", &.{"0.items"});
}

test "returnedParams: calls are followed up to the depth" {
    const helpers =
        \\const S = struct { items: []u8, fn all(s: *S) []u8 { return s.items; } };
        \\fn one(x: []u8) []u8 { return x; }
        \\fn two(x: []u8) []u8 { return one(x); }
        \\fn three(x: []u8) []u8 { return two(x); }
        \\
    ;
    try expectReturned(helpers ++ "fn f(buf: []u8) []u8 { return two(buf); }", &.{"0"});
    try expectReturned(helpers ++ "fn f(buf: []u8) []u8 { return three(buf); }", &.{});
    try expectReturned(helpers ++ "fn f(s: *S) []u8 { return s.all(); }", &.{"0.items"});
    try expectReturned(helpers ++ "fn f(buf: []u8) []u8 { return f(buf); }", &.{});
    try expectReturned("const std = @import(\"std\");\nfn f(buf: []u8) ![]u8 { return std.fmt.bufPrint(buf, \"\", .{}); }", &.{"0"});
}

test "returnedParams: memory of an allocator that the function gets" {
    const code =
        \\const std = @import("std");
        \\const A = std.mem.Allocator;
        \\const Fba = std.heap.FixedBufferAllocator;
        \\const Arena = std.heap.ArenaAllocator;
        \\const S = struct { gpa: A, arena: Arena };
        \\
    ;
    try expectReturned(code ++ "fn f(gpa: A) !*u8 { return gpa.create(u8); }", &.{"0.MEMORY"});
    try expectReturned(code ++ "fn f(s: *S) ![]u8 { const a = s.gpa; const m = try a.alloc(u8, 1); return m[0..]; }", &.{"0.gpa.MEMORY"});
    try expectReturned(code ++ "fn f(s: *S) !*u8 { return s.arena.allocator().create(u8); }", &.{"0.arena.MEMORY"});
    try expectReturned(code ++ "fn f(s: *S) A { return s.arena.allocator(); }", &.{ "0", "0.arena.MEMORY>MEMORY" });
    try expectReturned(code ++ "fn f(buf: []u8) !*u8 { var fba = Fba.init(buf); return fba.allocator().create(u8); }", &.{"0"});
    try expectReturned(code ++ "fn f(buf: []u8) Fba { return Fba.init(buf); }", &.{ "0", "0>MEMORY" });
    try expectReturned(code ++ "fn f(gpa: A) !*u8 { var arena = Arena.init(gpa); return arena.allocator().create(u8); }", &.{"0.MEMORY"});
    try expectReturned(code ++ "fn f(gpa: A) ![]u8 { return std.fmt.allocPrint(gpa, \"\", .{}); }", &.{"0.MEMORY"});
}

test "returnedParams: a constant that names itself ends" {
    try expectReturned("fn f(buf: []u8) []u8 { const a = b; const b = a; _ = buf; return a; }", &.{});
}
