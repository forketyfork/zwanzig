//! Whether the source shows that a value is fixed when the program is compiled: the data of
//! `@typeInfo`, the value of a `comptime` parameter, and code that the compiler runs.
//!
//! `comptime_known.zig` answers the opposite question: which expressions name a run-time value. What
//! it does not recognize counts as known there, which is right for the address of a constant. Here,
//! what is not recognized counts as run-time. A plain constant is not looked at either: its value
//! can be `null`, and the compiler accepts an unwrap of it that then panics.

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

    /// True for a value that is the same whenever the code runs, for each set of `comptime`
    /// arguments: data of `@typeInfo`, and a `comptime` parameter or a part of one.
    pub fn isFixed(self: ShownComptime, node: u32) bool {
        return self.isParameterValue(node, max_steps) or self.typeInfo(node, max_steps) != .no;
    }

    /// A `comptime` parameter, a field of one that is not behind a pointer, or a constant with
    /// such a value.
    fn isParameterValue(self: ShownComptime, node: u32, steps: u32) bool {
        if (steps == 0) return false;
        const tree = self.file.tree;
        const index: Node.Index = @enumFromInt(node);
        switch (tree.nodeTag(index)) {
            .grouped_expression, .unwrap_optional => return self.isParameterValue(@intFromEnum(tree.nodeData(index).node_and_token[0]), steps - 1),
            .field_access => {
                const base = @intFromEnum(tree.nodeData(index).node_and_token[0]);
                // A field of a pointer is a read of the memory behind it, and a member of a type can
                // be a `var`. Both have no container as the declared type of the base.
                const base_type = self.file.expr(base).declaredType() orelse return false;
                return base_type.container() != null and self.isParameterValue(base, steps - 1);
            },
            .identifier => {
                if (self.file.paramOf(node)) |param| {
                    return tree.tokenTag(param.comptime_noalias orelse return false) == .keyword_comptime;
                }
                return self.isParameterValue(self.localInitializer(node) orelse return false, steps - 1);
            },
            else => return false,
        }
    }

    const TypeInfo = enum {
        no,
        /// `@typeInfo(T)` or a part of it.
        data,
        /// A type that the data names. Its members are declarations, which can be a `var`.
        type,
    };

    fn typeInfo(self: ShownComptime, node: u32, steps: u32) TypeInfo {
        if (steps == 0) return .no;
        const tree = self.file.tree;
        const index: Node.Index = @enumFromInt(node);
        const data = tree.nodeData(index);
        const rest = steps - 1;
        switch (tree.nodeTag(index)) {
            .grouped_expression, .unwrap_optional => return self.typeInfo(@intFromEnum(data.node_and_token[0]), rest),
            .field_access => {
                const base, const name_token = data.node_and_token;
                if (self.typeInfo(@intFromEnum(base), rest) != .data) return .no;
                return if (holdsTypes(types.identifierName(tree, name_token) orelse return .no)) .type else .data;
            },
            .array_access => {
                const base, const element = data.node_and_node;
                return if (self.isFixedIndex(@intFromEnum(element), rest)) self.typeInfo(@intFromEnum(base), rest) else .no;
            },
            .deref => return self.typeInfo(@intFromEnum(data.node), rest),
            .slice, .slice_open, .slice_sentinel => {
                const full = tree.fullSlice(index) orelse return .no;
                if (!self.isFixedIndex(@intFromEnum(full.ast.start), rest)) return .no;
                if (full.ast.end.unwrap()) |end| if (!self.isFixedIndex(@intFromEnum(end), rest)) return .no;
                return self.typeInfo(@intFromEnum(full.ast.sliced), rest);
            },
            .builtin_call, .builtin_call_comma, .builtin_call_two, .builtin_call_two_comma => {
                const name = type_exprs.builtinCallName(tree, node) orelse return .no;
                return if (std.mem.eql(u8, name, "@typeInfo")) .data else .no;
            },
            .identifier => {
                const decl = self.file.declOf(node) orelse return .no;
                switch (decl.kind) {
                    .local_var, .container_var => {
                        const full = self.file.varDeclOf(node) orelse return .no;
                        if (!self.file.isConst(full)) return .no;
                        return self.typeInfo(@intFromEnum(full.ast.init_node.unwrap() orelse return .no), rest);
                    },
                    .capture => {
                        if (self.inlineForInput(decl)) |input| return self.typeInfo(input, rest);
                        return self.typeInfo(self.switchOperand(decl) orelse return .no, rest);
                    },
                    .param, .container_fn => return .no,
                }
            },
            else => return .no,
        }
    }

    /// The fields of `std.builtin.Type` that hold a type, an optional type or a list of types, in
    /// the names of all supported releases.
    fn holdsTypes(field: []const u8) bool {
        for ([_][]const u8{ "child", "type", "tag_type", "return_type", "backing_integer", "error_set", "payload", "field_types", "param_types", "sampled_image", "runtime_array", "sampled", "storage" }) |name| {
            if (std.mem.eql(u8, field, name)) return true;
        }
        return false;
    }

    /// A number, a `comptime` parameter or variable, or the index in an `inline for`.
    fn isFixedIndex(self: ShownComptime, node: u32, steps: u32) bool {
        if (steps == 0) return false;
        const tree = self.file.tree;
        switch (tree.nodeTag(@enumFromInt(node))) {
            .number_literal => return true,
            .identifier => {
                const decl = self.file.declOf(node) orelse return false;
                if (decl.kind == .capture) {
                    // The elements of anything but a range can be run-time values.
                    const input = self.inlineForInput(decl) orelse return false;
                    return tree.nodeTag(@enumFromInt(input)) == .for_range;
                }
                if (self.file.varDeclOf(node)) |full| {
                    if (full.comptime_token != null) return true;
                }
                if (self.isParameterValue(node, steps - 1)) return true;
                return self.isFixedIndex(self.localInitializer(node) orelse return false, steps - 1);
            },
            else => return false,
        }
    }

    /// The initializer of the `const` that the identifier names.
    fn localInitializer(self: ShownComptime, ident: u32) ?u32 {
        const full = self.file.varDeclOf(ident) orelse return null;
        if (!self.file.isConst(full)) return null;
        return @intFromEnum(full.ast.init_node.unwrap() orelse return null);
    }

    /// What an `inline for` runs over for the capture. Null for any other loop: it runs at run time.
    fn inlineForInput(self: ShownComptime, decl: Decl) ?u32 {
        const tree = self.file.tree;
        const loop = tree.fullFor(@enumFromInt(decl.node)) orelse return null;
        if (loop.inline_token == null) return null;
        var token = loop.payload_token;
        for (loop.ast.inputs) |input| {
            const by_pointer = tree.tokenTag(token) == .asterisk;
            const name = token + @intFromBool(by_pointer);
            if (name == decl.name_token) return @intFromEnum(input);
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
