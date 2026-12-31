//! Views: slices and pointers into the memory of another value, which the standard library, a
//! slice expression or the address of an array gives. Their types are not declared in the
//! analyzed source, so the shape of a view is derived from the expression that makes it.

const std = @import("std");
const call_utils = @import("../analysis/call_utils.zig");
const std_models = @import("std_models.zig");
const types = @import("types.zig");

const Ast = std.zig.Ast;
const Expr = types.Expr;
const max_depth = types.max_depth;

const Result = enum {
    /// `[]u8`, also with a sentinel.
    byte_slice,
    /// `*[N]u8`.
    byte_array_pointer,
    /// A slice of the type that the first argument names.
    slice_of_type_arg,
    /// A slice of the elements that the viewed argument has.
    slice_of_arg_elements,
    /// A slice over bytes read as the type that the first argument names.
    bytes_as_slice,
    /// A pointer to bytes read as one value of the type that the first argument names.
    bytes_as_value,
    /// A node of `std.zig.Ast` with its lists of child nodes, or one such list.
    syntax_node,
};

/// A standard library function whose result points into the memory of the arguments at
/// `param_indices`, and what that result is. The result type is declared in the standard
/// library, where `Expr.declaredType` cannot see it, so `result` stands in for it.
pub const StdView = struct {
    /// The path below `std`, with the name of the function last.
    path: []const []const u8,
    param_indices: []const u32,
    result: Result,
};

/// Holds the names of every supported Zig release: `trimLeft` and `trimRight` exist in
/// 0.15.2 only, `bufPrintZ` up to 0.16.0, `bufPrintSentinel` since 0.16.0. Only functions
/// that return the view itself are listed; one that returns an optional or an iterator
/// needs more than the origin of its argument.
const std_views = [_]StdView{
    .{ .path = &.{ "fmt", "bufPrint" }, .param_indices = &.{0}, .result = .byte_slice },
    .{ .path = &.{ "fmt", "bufPrintZ" }, .param_indices = &.{0}, .result = .byte_slice },
    .{ .path = &.{ "fmt", "bufPrintSentinel" }, .param_indices = &.{0}, .result = .byte_slice },
    .{ .path = &.{ "ascii", "lowerString" }, .param_indices = &.{0}, .result = .byte_slice },
    .{ .path = &.{ "ascii", "upperString" }, .param_indices = &.{0}, .result = .byte_slice },
    .{ .path = &.{ "fs", "path", "basename" }, .param_indices = &.{0}, .result = .byte_slice },
    .{ .path = &.{ "fs", "path", "basenamePosix" }, .param_indices = &.{0}, .result = .byte_slice },
    .{ .path = &.{ "fs", "path", "basenameWindows" }, .param_indices = &.{0}, .result = .byte_slice },
    .{ .path = &.{ "fs", "path", "extension" }, .param_indices = &.{0}, .result = .byte_slice },
    .{ .path = &.{ "fs", "path", "stem" }, .param_indices = &.{0}, .result = .byte_slice },
    .{ .path = &.{ "mem", "sliceTo" }, .param_indices = &.{0}, .result = .slice_of_arg_elements },
    .{ .path = &.{ "mem", "span" }, .param_indices = &.{0}, .result = .slice_of_arg_elements },
    .{ .path = &.{ "mem", "trim" }, .param_indices = &.{1}, .result = .slice_of_type_arg },
    .{ .path = &.{ "mem", "trimStart" }, .param_indices = &.{1}, .result = .slice_of_type_arg },
    .{ .path = &.{ "mem", "trimEnd" }, .param_indices = &.{1}, .result = .slice_of_type_arg },
    .{ .path = &.{ "mem", "trimLeft" }, .param_indices = &.{1}, .result = .slice_of_type_arg },
    .{ .path = &.{ "mem", "trimRight" }, .param_indices = &.{1}, .result = .slice_of_type_arg },
    .{ .path = &.{ "mem", "asBytes" }, .param_indices = &.{0}, .result = .byte_array_pointer },
    .{ .path = &.{ "mem", "sliceAsBytes" }, .param_indices = &.{0}, .result = .byte_slice },
    .{ .path = &.{ "mem", "bytesAsSlice" }, .param_indices = &.{1}, .result = .bytes_as_slice },
    .{ .path = &.{ "mem", "bytesAsValue" }, .param_indices = &.{1}, .result = .bytes_as_value },
};

/// The methods of `std.zig.Ast` that put child nodes into the buffer of the caller and return
/// slices of it. Most code that analyzes Zig code calls them.
const syntax_tree_views = [_]StdView{
    syntaxTreeView("arrayInitDotTwo"),
    syntaxTreeView("arrayInitOne"),
    syntaxTreeView("blockStatements"),
    syntaxTreeView("builtinCallParams"),
    syntaxTreeView("callOne"),
    syntaxTreeView("containerDeclTwo"),
    syntaxTreeView("fnProtoOne"),
    syntaxTreeView("fnProtoSimple"),
    syntaxTreeView("fullArrayInit"),
    syntaxTreeView("fullCall"),
    syntaxTreeView("fullContainerDecl"),
    syntaxTreeView("fullFnProto"),
    syntaxTreeView("fullStructInit"),
    syntaxTreeView("structInitDotTwo"),
    syntaxTreeView("structInitOne"),
    syntaxTreeView("taggedUnionTwo"),
};

const syntax_tree_type = [_][]const u8{ "zig", "Ast" };

fn syntaxTreeView(comptime method: []const u8) StdView {
    return .{ .path = &(syntax_tree_type ++ .{method}), .param_indices = &.{0}, .result = .syntax_node };
}

/// The fields of the results of `syntax_tree_views` that lead to memory of the buffer. The other
/// fields are tokens and nodes, which are integers.
const syntax_list_path = [_][]const u8{ "ast", "elements", "fields", "members", "params" };

fn isOnSyntaxListPath(name: []const u8) bool {
    for (syntax_list_path) |candidate| {
        if (std.mem.eql(u8, candidate, name)) return true;
    }
    return false;
}

/// The standard library view function that the call names, also through an alias of the function,
/// of its namespace or of `std`.
pub fn stdView(call: Expr) ?*const StdView {
    var buffer: [1]Ast.Node.Index = undefined;
    const full = call.file.tree.fullCall(&buffer, @enumFromInt(call.node)) orelse return null;
    var callee = call.at(full.ast.fn_expr);
    for (0..max_depth) |_| {
        switch (callee.tag()) {
            .identifier => callee = callee.aliasInit() orelse return null,
            .field_access => {
                const name = callee.file.tree.tokenSlice(callee.data().node_and_token[1]);
                for (&std_views) |*view| {
                    // The name is the cheaper test, and most calls fail it.
                    if (!std.mem.eql(u8, view.path[view.path.len - 1], name)) continue;
                    if (callee.isStdPath(view.path)) return view;
                }
                for (&syntax_tree_views) |*view| {
                    if (!std.mem.eql(u8, view.path[view.path.len - 1], name)) continue;
                    const receiver_type = callee.at(callee.data().node_and_token[0]).declaredType() orelse return null;
                    return if (receiver_type.pointeeOrSelf().isStdPath(&syntax_tree_type)) view else null;
                }
                return null;
            },
            else => return null,
        }
    }
    return null;
}

pub const Indirection = enum { none, pointer, slice };

pub const Element = union(enum) {
    byte,
    /// The type expression of an element.
    typed: Expr,
    /// The type expression that the bytes of a buffer are read as. Such a value is whatever
    /// the bytes hold, so nothing ties it to the memory it is read from.
    reinterpreted: Expr,
    unresolved,
};

pub const View = union(enum) {
    /// A slice, or a pointer to an array: it has a `len` and elements.
    sequence: struct { indirection: Indirection, element: Element },
    /// A pointer to bytes read as one value of the type that the expression names.
    reinterpreted_value: Expr,
    /// What a method of `std.zig.Ast` returns over the buffer that it was given.
    syntax_node,
};

/// The shape of `expr` when it is a view: the result of a `std_views` function, a slice
/// expression, the address of an array, the items of a standard list, or a variable initialized with one of these.
pub fn viewOf(expr: Expr) ?View {
    return viewAt(expr, max_depth);
}

fn viewAt(expr: Expr, depth: u32) ?View {
    if (depth == 0) return null;
    const tree = expr.file.tree;

    switch (expr.tag()) {
        .identifier => {
            const decl = expr.file.varDeclOf(expr.node) orelse return null;
            if (decl.ast.type_node != .none) return null;
            return viewAt(expr.at(decl.ast.init_node.unwrap() orelse return null), depth - 1);
        },
        .field_access => {
            const element = std_models.itemsElementType(expr, depth - 1) orelse return null;
            return .{ .sequence = .{ .indirection = .slice, .element = .{ .typed = element } } };
        },
        .grouped_expression, .unwrap_optional => return viewAt(expr.at(expr.data().node_and_token[0]), depth - 1),
        .@"try" => return viewAt(expr.at(expr.data().node), depth - 1),
        // A view is a slice or pointer already, so a handler that yields a value must
        // coerce to the same elements: `bufPrint(&buf, ...) catch "?"` is still bytes.
        .@"catch", .@"orelse" => return viewAt(expr.at(expr.data().node_and_node[0]), depth - 1),
        .slice, .slice_open, .slice_sentinel => {
            const slice = tree.fullSlice(@enumFromInt(expr.node)) orelse return null;
            const operand = expr.at(slice.ast.sliced);
            const sliced = viewAt(operand, depth - 1) orelse
                return .{ .sequence = .{ .indirection = .slice, .element = elementOfViewed(operand, depth - 1) } };
            return switch (sliced) {
                .sequence => |sequence| .{ .sequence = .{ .indirection = .slice, .element = sequence.element } },
                .reinterpreted_value, .syntax_node => null,
            };
        },
        .address_of => {
            const operand = expr.at(expr.data().node);
            const operand_type = operand.declaredTypeAt(depth - 1) orelse return null;
            if (!operand_type.isArrayTypeAt(depth - 1)) return null;
            return .{ .sequence = .{ .indirection = .pointer, .element = elementOfViewed(operand, depth - 1) } };
        },
        .call, .call_comma, .call_one, .call_one_comma => {
            const view = stdView(expr) orelse return null;
            switch (view.result) {
                .byte_slice => return .{ .sequence = .{ .indirection = .slice, .element = .byte } },
                .byte_array_pointer => return .{ .sequence = .{ .indirection = .pointer, .element = .byte } },
                .slice_of_type_arg => {
                    const type_arg = callArg(expr, 0) orelse return null;
                    return .{ .sequence = .{ .indirection = .slice, .element = .{ .typed = type_arg } } };
                },
                .slice_of_arg_elements => {
                    const arg = callArg(expr, view.param_indices[0]) orelse return null;
                    return .{ .sequence = .{ .indirection = .slice, .element = elementOfViewed(arg, depth - 1) } };
                },
                .bytes_as_slice => {
                    const type_arg = callArg(expr, 0) orelse return null;
                    return .{ .sequence = .{ .indirection = .slice, .element = .{ .reinterpreted = type_arg } } };
                },
                .bytes_as_value => return .{ .reinterpreted_value = callArg(expr, 0) orelse return null },
                .syntax_node => return .syntax_node,
            }
        },
        else => return null,
    }
}

fn callArg(call: Expr, index: usize) ?Expr {
    return call.at(call_utils.callParam(call.file.tree, call.node, index) orelse return null);
}

/// The element of the array, slice or pointer that `arg` hands to a view function, as `&buf`,
/// `buf[0..n]`, a typed pointer or another view.
fn elementOfViewed(arg: Expr, depth: u32) Element {
    if (depth == 0) return .unresolved;
    if (viewAt(arg, depth - 1)) |view| return switch (view) {
        .sequence => |sequence| sequence.element,
        .reinterpreted_value, .syntax_node => .unresolved,
    };

    var storage = arg;
    while (true) {
        switch (storage.tag()) {
            .address_of => storage = storage.at(storage.data().node),
            .grouped_expression => storage = storage.at(storage.data().node_and_token[0]),
            .slice, .slice_open, .slice_sentinel => {
                const slice = storage.file.tree.fullSlice(@enumFromInt(storage.node)) orelse return .unresolved;
                storage = storage.at(slice.ast.sliced);
            },
            else => break,
        }
    }
    const storage_type = storage.declaredTypeAt(depth - 1) orelse return .unresolved;
    return .{ .typed = storage_type.elementType() orelse return .unresolved };
}

/// What is read through a pointer or a slice: a field of the pointee, or an element.
pub const Access = enum { field, element };

/// The type of what a view yields when it is read through: an element of a sequence, or the
/// value behind a pointer to one.
pub fn readType(expr: Expr, access: Access, depth: u32) ?Expr {
    switch (viewAt(expr, depth) orelse return null) {
        .sequence => |sequence| {
            if (access != .element) return null;
            return switch (sequence.element) {
                .typed, .reinterpreted => |type_expr| type_expr,
                .byte, .unresolved => null,
            };
        },
        .reinterpreted_value => |type_expr| return if (access == .field) type_expr else null,
        .syntax_node => return null,
    }
}

/// True when `expr` reads through a view something that cannot point into the viewed memory:
/// the length, a byte, or a value that reinterpreted bytes hold, unless its declared type is a
/// pointer or slice. Elements of a declared type are left to `Expr.declaredType`.
pub fn isPointerFreeRead(expr: Expr) bool {
    var current = expr;
    var reads_syntax_list = true;
    while (true) {
        switch (current.tag()) {
            .field_access => {
                const base_node, const name_token = current.data().node_and_token;
                if (!isOnSyntaxListPath(expr.file.tree.tokenSlice(name_token))) reads_syntax_list = false;
                const base = current.at(base_node);
                if (viewOf(base)) |view| return switch (view) {
                    // `len` and `ptr` are the slice's own fields: only a direct read of `len` counts.
                    .sequence => current.node == expr.node and std.mem.eql(u8, expr.file.tree.tokenSlice(name_token), "len"),
                    .reinterpreted_value => !expr.isIndirect(),
                    .syntax_node => !reads_syntax_list,
                };
                current = base;
            },
            .array_access => {
                const base = current.at(current.data().node_and_node[0]);
                reads_syntax_list = false;
                if (viewOf(base)) |view| return switch (view) {
                    .sequence => |sequence| switch (sequence.element) {
                        .byte => true,
                        .reinterpreted => !expr.isIndirect(),
                        .typed, .unresolved => false,
                    },
                    .reinterpreted_value => false,
                    .syntax_node => true,
                };
                current = base;
            },
            .grouped_expression, .unwrap_optional => current = current.at(current.data().node_and_token[0]),
            else => return false,
        }
    }
}

test "the shape of a view comes from the expression that makes it" {
    const code: [:0]const u8 =
        \\const std = @import("std");
        \\const print = std.fmt.bufPrint;
        \\fn f(bytes: []u8) !void {
        \\    var words: [4]u16 = undefined;
        \\    const text = try print(bytes, "x", .{});
        \\    const slice = words[1..];
        \\    const pointer = &words;
        \\    const header = std.mem.bytesAsValue(u32, bytes);
        \\    const other = bytes.len;
        \\}
    ;
    var source = @import("../source.zig").Source.init(std.testing.allocator, "test.zig", code);
    defer source.deinit();
    const file = try source.semantics();

    var seen: usize = 0;
    for (0..file.bindings.declCount()) |index| {
        const decl = file.bindings.decl(@enumFromInt(index));
        if (decl.kind != .local_var) continue;
        const name = file.tree.tokenSlice(decl.name_token);
        const full = file.tree.fullVarDecl(@enumFromInt(decl.node)) orelse return error.TestUnexpectedResult;
        const init_node = full.ast.init_node.unwrap() orelse return error.TestUnexpectedResult;
        const view = viewOf(file.expr(@intFromEnum(init_node)));
        seen += 1;
        if (std.mem.eql(u8, name, "text")) {
            try std.testing.expectEqual(Indirection.slice, view.?.sequence.indirection);
            try std.testing.expectEqual(Element.byte, view.?.sequence.element);
        } else if (std.mem.eql(u8, name, "slice")) {
            try std.testing.expectEqual(Indirection.slice, view.?.sequence.indirection);
            try std.testing.expectEqual(types.Shape.pointer_free, view.?.sequence.element.typed.shape());
        } else if (std.mem.eql(u8, name, "pointer")) {
            try std.testing.expectEqual(Indirection.pointer, view.?.sequence.indirection);
        } else if (std.mem.eql(u8, name, "header")) {
            try std.testing.expectEqual(types.Shape.pointer_free, view.?.reinterpreted_value.shape());
        } else {
            try std.testing.expectEqual(null, view);
        }
    }
    try std.testing.expectEqual(@as(usize, 6), seen);
}
