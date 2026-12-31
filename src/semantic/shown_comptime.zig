//! Whether the source shows that the compiler evaluates an expression.
//!
//! `comptime_known.zig` answers the opposite question: which expressions name a run-time value. What
//! it does not recognize counts as known there, which is right for the address of a constant. Here,
//! what is not recognized counts as run-time. A constant pointer is known, but the memory behind it
//! is not, so a read through a pointer is never shown. The data of `@typeInfo` is the exception:
//! all its pointers lead to constants.

const std = @import("std");
const Decl = @import("../bindings.zig").Decl;
const type_exprs = @import("../analysis/type_exprs.zig");
const types = @import("types.zig");

const Ast = std.zig.Ast;
const File = types.File;
const Node = Ast.Node;

/// Longer chains of names count as run-time.
const max_steps = 32;

pub const ShownComptime = struct {
    file: *const File,
    fn_node: u32,
    parent_map: []const u32,

    /// True when the function returns a type. The compiler evaluates each call of it.
    pub fn isTypeFunction(self: ShownComptime) bool {
        const tree = self.file.tree;
        var buffer: [1]Node.Index = undefined;
        const proto = tree.fullFnProto(&buffer, @enumFromInt(self.fn_node)) orelse return false;
        const return_type = proto.ast.return_type.unwrap() orelse return false;
        if (tree.tokenTag(tree.firstToken(return_type) - 1) == .bang) return false;
        return tree.nodeTag(return_type) == .identifier and
            std.mem.eql(u8, tree.tokenSlice(tree.nodeMainToken(return_type)), "type");
    }

    /// True for code of the function in a `comptime` block or expression.
    pub fn isUnderComptime(self: ShownComptime, node: u32) bool {
        const tree = self.file.tree;
        const token = tree.nodeMainToken(@enumFromInt(node));
        // A `comptime` around the function does not run the body of the function.
        const fn_token = tree.firstToken(@enumFromInt(self.fn_node));
        for (self.file.comptime_ranges) |range| {
            if (range.first > fn_token and range.first <= token and token <= range.last) return true;
        }
        return false;
    }

    /// True when the source shows that the value of the expression is known at compile time.
    pub fn isKnown(self: ShownComptime, node: u32) bool {
        return self.isKnownWithin(node, max_steps) or self.isTypeInfo(node, max_steps);
    }

    fn isKnownWithin(self: ShownComptime, node: u32, steps: u32) bool {
        if (steps == 0) return false;
        const tree = self.file.tree;
        const index: Node.Index = @enumFromInt(node);
        const data = tree.nodeData(index);
        const rest = steps - 1;

        var buffer: [2]Node.Index = undefined;
        if (tree.fullStructInit(&buffer, index)) |full| return self.areKnown(full.ast.fields, rest);
        if (tree.fullArrayInit(&buffer, index)) |full| return self.areKnown(full.ast.elements, rest);
        switch (tree.nodeTag(index)) {
            .number_literal, .char_literal, .string_literal, .multiline_string_literal, .enum_literal, .error_value => return true,
            .@"comptime" => return true,
            .grouped_expression, .unwrap_optional => return self.isKnownWithin(@intFromEnum(data.node_and_token[0]), rest),
            .identifier => return self.isKnownName(node, rest),
            .field_access => {
                const base = @intFromEnum(data.node_and_token[0]);
                const base_expr = self.file.expr(base);
                if (base_expr.container()) |holder| {
                    const name = types.identifierName(tree, data.node_and_token[1]) orelse return false;
                    return isEvaluatedConstant(holder.file, holder.varDecl(name) orelse return false);
                }
                // A field of a pointer is a read of the memory behind it.
                const base_type = base_expr.declaredType() orelse return false;
                return base_type.container() != null and self.isKnownWithin(base, rest);
            },
            .array_access => {
                const base, const element = data.node_and_node;
                const base_type = self.file.expr(@intFromEnum(base)).declaredType() orelse return false;
                return base_type.isArrayType() and self.isKnownWithin(@intFromEnum(base), rest) and self.isKnownWithin(@intFromEnum(element), rest);
            },
            .builtin_call, .builtin_call_comma, .builtin_call_two, .builtin_call_two_comma => {
                const name = type_exprs.builtinCallName(tree, node) orelse return false;
                if (!std.mem.eql(u8, name, "@as")) return false;
                const params = tree.builtinCallParams(&buffer, index) orelse return false;
                return params.len == 2 and self.isKnownWithin(@intFromEnum(params[1]), rest);
            },
            else => return false,
        }
    }

    fn areKnown(self: ShownComptime, nodes: []const Node.Index, steps: u32) bool {
        for (nodes) |node| {
            if (!self.isKnownWithin(@intFromEnum(node), steps)) return false;
        }
        return true;
    }

    fn isKnownName(self: ShownComptime, ident: u32, steps: u32) bool {
        const tree = self.file.tree;
        const decl = self.file.declOf(ident) orelse {
            // `null`, `true`, `u8`: names without a declaration
            return true;
        };
        switch (decl.kind) {
            .param => {
                const param = self.file.paramOf(ident) orelse return false;
                return tree.tokenTag(param.comptime_noalias orelse return false) == .keyword_comptime;
            },
            .container_var => return isEvaluatedConstant(self.file, self.file.varDeclOf(ident) orelse return false),
            .local_var => {
                const full = self.file.varDeclOf(ident) orelse return false;
                if (full.comptime_token != null) return true;
                if (!self.file.isConst(full)) return false;
                return self.isKnownWithin(@intFromEnum(full.ast.init_node.unwrap() orelse return false), steps);
            },
            .capture => {
                const input = self.inlineForInput(decl) orelse return false;
                if (input.by_pointer) return false;
                // An element of a slice is behind a pointer.
                var buffer: [2]Node.Index = undefined;
                const is_array = tree.fullArrayInit(&buffer, @enumFromInt(input.node)) != null or
                    self.file.expr(input.node).isArrayValue();
                return is_array and self.isKnownWithin(input.node, steps);
            },
            .container_fn => return false,
        }
    }

    /// A constant of a container. Its value is the result of its initializer, which the compiler
    /// always evaluates. An `extern` one has no initializer, and a weak symbol can be missing.
    fn isEvaluatedConstant(file: *const File, declaration: Ast.full.VarDecl) bool {
        var full = declaration;
        for (0..max_steps) |_| {
            if (!file.isConst(full)) return false;
            const init_node = full.ast.init_node.unwrap() orelse return false;
            if (file.tree.nodeTag(init_node) != .identifier) {
                const builtin = type_exprs.builtinCallName(file.tree, @intFromEnum(init_node)) orelse return true;
                return !std.mem.eql(u8, builtin, "@extern");
            }
            // Another name of a constant, or `null` and the like.
            full = file.varDeclOf(@intFromEnum(init_node)) orelse return true;
        }
        return false;
    }

    /// `@typeInfo(T)`, anything that is read from it, and the names of these.
    fn isTypeInfo(self: ShownComptime, node: u32, steps: u32) bool {
        if (steps == 0) return false;
        const tree = self.file.tree;
        const index: Node.Index = @enumFromInt(node);
        const data = tree.nodeData(index);
        const rest = steps - 1;
        switch (tree.nodeTag(index)) {
            .grouped_expression, .unwrap_optional, .field_access => return self.isTypeInfo(@intFromEnum(data.node_and_token[0]), rest),
            .array_access => return self.isTypeInfo(@intFromEnum(data.node_and_node[0]), rest),
            .deref => return self.isTypeInfo(@intFromEnum(data.node), rest),
            .slice, .slice_open, .slice_sentinel => {
                const full = tree.fullSlice(index) orelse return false;
                return self.isTypeInfo(@intFromEnum(full.ast.sliced), rest);
            },
            .builtin_call, .builtin_call_comma, .builtin_call_two, .builtin_call_two_comma => {
                return std.mem.eql(u8, type_exprs.builtinCallName(tree, node) orelse return false, "@typeInfo");
            },
            .identifier => {
                const decl = self.file.declOf(node) orelse return false;
                switch (decl.kind) {
                    .local_var, .container_var => {
                        const full = self.file.varDeclOf(node) orelse return false;
                        if (!self.file.isConst(full)) return false;
                        return self.isTypeInfo(@intFromEnum(full.ast.init_node.unwrap() orelse return false), rest);
                    },
                    .capture => {
                        if (self.inlineForInput(decl)) |input| return self.isTypeInfo(input.node, rest);
                        return self.isTypeInfo(self.switchOperand(decl) orelse return false, rest);
                    },
                    .param, .container_fn => return false,
                }
            },
            else => return false,
        }
    }

    const Input = struct { node: u32, by_pointer: bool };

    /// What an `inline for` runs over for the capture. Null for any other loop: it runs at run time.
    fn inlineForInput(self: ShownComptime, decl: Decl) ?Input {
        const tree = self.file.tree;
        const loop = tree.fullFor(@enumFromInt(decl.node)) orelse return null;
        if (loop.inline_token == null) return null;
        var token = loop.payload_token;
        for (loop.ast.inputs) |input| {
            const by_pointer = tree.tokenTag(token) == .asterisk;
            const name = token + @intFromBool(by_pointer);
            if (name == decl.name_token) return .{ .node = @intFromEnum(input), .by_pointer = by_pointer };
            token = name + 2;
        }
        return null;
    }

    /// The operand of the `switch` whose prong captures the name.
    fn switchOperand(self: ShownComptime, decl: Decl) ?u32 {
        const tree = self.file.tree;
        if (tree.fullSwitchCase(@enumFromInt(decl.node)) == null) return null;
        const full = tree.fullSwitch(@enumFromInt(self.parent_map[decl.node])) orelse return null;
        return @intFromEnum(full.ast.condition);
    }
};
