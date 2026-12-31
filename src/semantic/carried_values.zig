//! Which values an expression may carry to the place that gets its value: `buf` for
//! `@ptrCast(buf)`, `.{ .items = buf }`, `if (c) buf else null` and `wrap(buf)`.
//!
//! The answer is an upper bound. A value that may be carried is listed, so a resource that is not
//! listed stays where it is.

const std = @import("std");
const ast_walk = @import("../ast_walk.zig");
const type_exprs = @import("../analysis/type_exprs.zig");
const argument_use = @import("argument_use.zig");
const types = @import("types.zig");
const views = @import("views.zig");

const Ast = std.zig.Ast;
const Expr = types.Expr;
const Error = std.mem.Allocator.Error;

pub const Carried = struct {
    /// A variable, or a field, an element or a pointee of one.
    value: Expr,
    /// The expression takes the address of the value or a slice of it.
    addressed: bool = false,
    /// Only one of several values is carried, which depends on a condition.
    conditional: bool = false,
    /// The value is computed from this one: `buf.ptr + offset`.
    computed: bool = false,
    /// The value is the receiver of a method of the standard library that is not known to give a
    /// pointer to it. For a handle this means that the result does not hold it: `file.stat(io)`.
    receiver_of_std: bool = false,
    /// The value is a part of a larger one: a field of a literal, or an argument of a call.
    wrapped: bool = false,
    /// A call got the value, and its result may hold it.
    through_call: bool = false,
};

/// Adds the values that `expr` may carry. The caller owns the list.
pub fn collect(allocator: std.mem.Allocator, expr: Expr, found: *std.ArrayList(Carried)) Error!void {
    var collector: Collector = .{ .allocator = allocator, .found = found };
    try collector.add(.{ .value = expr });
}

const Collector = struct {
    allocator: std.mem.Allocator,
    found: *std.ArrayList(Carried),

    fn add(self: *Collector, carried: Carried) Error!void {
        const expr = carried.value;
        const tree = expr.file.tree;
        const node: Ast.Node.Index = @enumFromInt(expr.node);
        var next = carried;

        switch (expr.tag()) {
            .identifier, .field_access, .array_access, .deref => try self.found.append(self.allocator, carried),
            .grouped_expression, .unwrap_optional => {
                next.value = expr.at(expr.data().node_and_token[0]);
                try self.add(next);
            },
            .@"try", .@"comptime", .@"nosuspend" => {
                next.value = expr.at(expr.data().node);
                try self.add(next);
            },
            .address_of => {
                next.value = expr.at(expr.data().node);
                next.addressed = true;
                try self.add(next);
            },
            .slice, .slice_open, .slice_sentinel => {
                const slice = tree.fullSlice(node) orelse return;
                next.value = expr.at(slice.ast.sliced);
                next.addressed = true;
                try self.add(next);
            },
            // `buf.ptr + offset` points into the same memory.
            .add, .add_wrap, .sub, .sub_wrap => {
                const left, const right = expr.data().node_and_node;
                for ([_]Ast.Node.Index{ left, right }) |operand| {
                    next.value = expr.at(operand);
                    next.computed = true;
                    try self.add(next);
                }
            },
            .@"catch", .@"orelse" => {
                const value, const other = expr.data().node_and_node;
                try self.addArms(carried, &.{ value, other });
            },
            .@"if", .if_simple => {
                const full = tree.fullIf(node) orelse return;
                try self.addArms(carried, &.{full.ast.then_expr});
                if (full.ast.else_expr.unwrap()) |else_expr| try self.addArms(carried, &.{else_expr});
            },
            .@"switch", .switch_comma => {
                for (tree.switchFull(node).ast.cases) |case_node| {
                    const case = tree.fullSwitchCase(case_node) orelse continue;
                    try self.addArms(carried, &.{case.ast.target_expr});
                }
                try self.addBreaks(carried);
            },
            .block, .block_semicolon, .block_two, .block_two_semicolon => try self.addBreaks(carried),
            .@"while", .while_simple, .while_cont => {
                try self.addBreaks(carried);
                const full = tree.fullWhile(node) orelse return;
                if (full.ast.else_expr.unwrap()) |else_expr| try self.addArms(carried, &.{else_expr});
            },
            .@"for", .for_simple => {
                try self.addBreaks(carried);
                const full = tree.fullFor(node) orelse return;
                if (full.ast.else_expr.unwrap()) |else_expr| try self.addArms(carried, &.{else_expr});
            },
            // An arm that leaves the block with a value: `break :blk if (c) d else break :blk p`.
            .@"break" => try self.addArms(carried, &.{expr.data().opt_token_and_opt_node[1].unwrap() orelse return}),
            // An arm that leaves the function with a value: `0 => return p`.
            .@"return" => try self.addArms(carried, &.{expr.data().opt_node.unwrap() orelse return}),
            .builtin_call, .builtin_call_comma, .builtin_call_two, .builtin_call_two_comma => {
                next.value = castOperand(expr) orelse fieldOfParent(expr) orelse return;
                // `@intFromPtr(p)` is a number that leads to `p`, and not a name of `p`.
                if (pointerCastOperand(expr) == null) next.wrapped = true;
                try self.add(next);
            },
            .call, .call_comma, .call_one, .call_one_comma => try self.addCall(carried),
            else => {
                var struct_buffer: [2]Ast.Node.Index = undefined;
                if (tree.fullStructInit(&struct_buffer, node)) |struct_init| {
                    return self.addParts(carried, struct_init.ast.fields);
                }
                var array_buffer: [2]Ast.Node.Index = undefined;
                if (tree.fullArrayInit(&array_buffer, node)) |array_init| {
                    return self.addParts(carried, array_init.ast.elements);
                }
            },
        }
    }

    fn addArms(self: *Collector, carried: Carried, arms: []const Ast.Node.Index) Error!void {
        for (arms) |arm| {
            var next = carried;
            next.value = carried.value.at(arm);
            next.conditional = true;
            try self.add(next);
        }
    }

    fn addParts(self: *Collector, carried: Carried, parts: []const Ast.Node.Index) Error!void {
        for (parts) |part| try self.add(.{
            .value = carried.value.at(part),
            .conditional = carried.conditional,
            .wrapped = true,
            .receiver_of_std = carried.receiver_of_std,
            .through_call = carried.through_call,
        });
    }

    /// The values of the `break` statements that leave the block or the loop.
    fn addBreaks(self: *Collector, carried: Carried) Error!void {
        const tree = carried.value.file.tree;
        var visitor: Breaks = .{ .collector = self, .carried = carried, .label = labelOf(tree, carried.value.node), .is_loop = isLoop(carried.value.tag()) };
        try ast_walk.walkChildren(Breaks, tree, carried.value.node, &visitor, Breaks.visit);
    }

    const Breaks = struct {
        collector: *Collector,
        carried: Carried,
        label: ?[]const u8,
        /// The value is that of a loop, which a `break` without a label leaves.
        is_loop: bool,
        /// Inside a loop in the visited code, where a `break` without a label belongs to that loop.
        in_loop: bool = false,

        fn visit(tree: *const Ast, node: u32, self: *Breaks) Error!void {
            const node_tag = tree.nodeTag(@enumFromInt(node));
            switch (node_tag) {
                .@"break" => {
                    const label_token, const value = tree.nodeData(@enumFromInt(node)).opt_token_and_opt_node;
                    const leaves = if (label_token.unwrap()) |token|
                        self.label != null and std.mem.eql(u8, tree.tokenSlice(token), self.label.?)
                    else
                        self.is_loop and !self.in_loop;
                    if (leaves) try self.collector.addArms(self.carried, &.{value.unwrap() orelse return});
                    return;
                },
                .fn_decl, .test_decl => return,
                else => {},
            }
            const outer = self.in_loop;
            defer self.in_loop = outer;
            if (isLoop(node_tag)) self.in_loop = true;
            try ast_walk.walkChildren(Breaks, tree, node, self, visit);
        }
    };

    fn isLoop(node_tag: Ast.Node.Tag) bool {
        return switch (node_tag) {
            .@"while", .while_simple, .while_cont, .@"for", .for_simple => true,
            else => false,
        };
    }

    /// `blk` of `blk: { ... }` and `blk: while (...)`.
    fn labelOf(tree: *const Ast, node: u32) ?[]const u8 {
        const first = tree.firstToken(@enumFromInt(node));
        const main = tree.nodeMainToken(@enumFromInt(node));
        if (tree.tokenTag(first) == .identifier and tree.tokenTag(first + 1) == .colon) return tree.tokenSlice(first);
        if (main >= 2 and tree.tokenTag(main - 1) == .colon and tree.tokenTag(main - 2) == .identifier) return tree.tokenSlice(main - 2);
        return null;
    }

    fn addCall(self: *Collector, carried: Carried) Error!void {
        const call = carried.value;
        var buffer: [1]Ast.Node.Index = undefined;
        const full = call.file.tree.fullCall(&buffer, @enumFromInt(call.node)) orelse return;
        if (views.stdView(call)) |view| {
            for (view.param_indices) |index| {
                if (index >= full.ast.params.len) continue;
                var next = carried;
                next.value = call.at(full.ast.params[index]);
                next.addressed = true;
                try self.add(next);
            }
            return;
        }
        if (!argument_use.returnsView(call) and argument_use.returnsNoArgument(call)) return;
        const fn_expr = call.at(full.ast.fn_expr);
        var passed = carried;
        passed.through_call = true;
        if (fn_expr.tag() == .field_access) {
            var receiver = passed;
            receiver.receiver_of_std = argument_use.isStdValue(fn_expr) and !argument_use.returnsView(call);
            try self.addParts(receiver, &.{fn_expr.data().node_and_token[0]});
        }
        try self.addParts(passed, full.ast.params);
    }
};

/// `field_ptr` of `@fieldParentPtr("name", field_ptr)`, which points into the parent.
fn fieldOfParent(expr: Expr) ?Expr {
    const tree = expr.file.tree;
    const name = type_exprs.builtinCallName(tree, expr.node) orelse return null;
    if (!std.mem.eql(u8, name, "@fieldParentPtr")) return null;
    var buffer: [2]Ast.Node.Index = undefined;
    const params = tree.builtinCallParams(&buffer, @enumFromInt(expr.node)) orelse return null;
    return if (params.len == 2) expr.at(params[1]) else null;
}

/// The operand of a cast from one pointer type to another, whose result names the same memory.
pub fn pointerCastOperand(expr: Expr) ?Expr {
    const name = type_exprs.builtinCallName(expr.file.tree, expr.node) orelse return null;
    for ([_][]const u8{ "@addrSpaceCast", "@alignCast", "@as", "@constCast", "@ptrCast", "@volatileCast" }) |cast| {
        if (std.mem.eql(u8, name, cast)) return castOperand(expr);
    }
    return null;
}

/// The operand of a cast that keeps the value: a pointer cast, or a cast between a number and a
/// pointer or a handle.
pub fn castOperand(expr: Expr) ?Expr {
    const tree = expr.file.tree;
    const name = type_exprs.builtinCallName(tree, expr.node) orelse return null;
    var buffer: [2]Ast.Node.Index = undefined;
    const params = tree.builtinCallParams(&buffer, @enumFromInt(expr.node)) orelse return null;
    if (std.mem.eql(u8, name, "@as")) return if (params.len == 2) expr.at(params[1]) else null;
    if (std.mem.eql(u8, name, "@unionInit")) return if (params.len == 3) expr.at(params[2]) else null;
    const casts = [_][]const u8{
        "@addrSpaceCast", "@alignCast",    "@bitCast",    "@constCast", "@enumFromInt",
        "@intCast",       "@intFromEnum",  "@intFromPtr", "@ptrCast",   "@ptrFromInt",
        "@truncate",      "@volatileCast",
    };
    for (casts) |cast| {
        if (std.mem.eql(u8, name, cast)) return if (params.len == 1) expr.at(params[0]) else null;
    }
    return null;
}
