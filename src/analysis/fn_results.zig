//! Syntactic checks for what a call yields, from the function declarations of the same file.

const std = @import("std");
const compat = @import("../compat.zig");
const call_resolver = @import("call_resolver.zig");
const Ast = std.zig.Ast;

/// True when `value_node` is a call and the file shows that the called function returns an
/// optional under an error union, as `fn find() !?u8`. `try` or `catch` on such a call removes the
/// error and leaves the optional.
///
/// The callee is matched by name: zwanzig has no resolved types. To stay on the safe side, every
/// function of the file with that name must have such a return type, and a call through a
/// namespace that comes from `@import`, as `other.find()`, never matches.
pub fn callYieldsOptionalUnderError(tree: *const Ast, value_node: u32) bool {
    const tags = tree.nodes.items(.tag);
    const datas = tree.nodes.items(.data);
    const main_tokens = tree.nodes.items(.main_token);

    var call_node = value_node;
    while (tags[call_node] == .grouped_expression) call_node = @intFromEnum(datas[call_node].node_and_token[0]);
    if (!call_resolver.isCallNode(tags[call_node])) return false;

    var call_buf: [1]Ast.Node.Index = undefined;
    const call = tree.fullCall(&call_buf, @enumFromInt(call_node)) orelse return false;
    const callee = @intFromEnum(call.ast.fn_expr);
    const name = switch (tags[callee]) {
        .identifier => tree.tokenSlice(main_tokens[callee]),
        .field_access => name: {
            const receiver, const name_token = datas[callee].node_and_token;
            if (isRootedAtImport(tree, @intFromEnum(receiver), max_alias_depth)) return false;
            break :name tree.tokenSlice(name_token);
        },
        else => return false,
    };

    var declared = false;
    for (tags, 0..) |tag, node| {
        if (tag != .fn_decl) continue;
        var proto_buf: [1]Ast.Node.Index = undefined;
        const proto = tree.fullFnProto(&proto_buf, @enumFromInt(node)) orelse continue;
        const name_token = proto.name_token orelse continue;
        if (!std.mem.eql(u8, tree.tokenSlice(name_token), name)) continue;
        if (!returnsOptionalUnderError(tree, proto)) return false;
        declared = true;
    }
    return declared;
}

const max_alias_depth = 8;

fn returnsOptionalUnderError(tree: *const Ast, proto: Ast.full.FnProto) bool {
    const tags = tree.nodes.items(.tag);
    const return_type = proto.ast.return_type.unwrap() orelse return false;
    const return_node = @intFromEnum(return_type);

    switch (tags[return_node]) {
        // `Error!?T`
        .error_union => return tags[@intFromEnum(tree.nodes.items(.data)[return_node].node_and_node[1])] == .optional_type,
        // `!?T`: the `!` of an inferred error set is not a part of the return type node
        .optional_type => {
            const first_token = tree.firstToken(return_type);
            return first_token > 0 and tree.tokens.items(.tag)[first_token - 1] == .bang;
        },
        else => return false,
    }
}

/// True for an expression such as `other` or `other.io` when the file declares `other` as
/// `@import(...)` or as a name inside such a namespace.
fn isRootedAtImport(tree: *const Ast, expr_node: u32, depth_left: u32) bool {
    const tags = tree.nodes.items(.tag);
    const datas = tree.nodes.items(.data);
    const main_tokens = tree.nodes.items(.main_token);

    var root = expr_node;
    while (tags[root] == .field_access) root = @intFromEnum(datas[root].node_and_token[0]);

    switch (tags[root]) {
        .builtin_call, .builtin_call_comma, .builtin_call_two, .builtin_call_two_comma => {
            return std.mem.eql(u8, tree.tokenSlice(main_tokens[root]), "@import");
        },
        .identifier => {
            if (depth_left == 0) return false;
            const name = tree.tokenSlice(main_tokens[root]);
            for (tree.rootDecls()) |decl| {
                const var_decl = tree.fullVarDecl(decl) orelse continue;
                if (!std.mem.eql(u8, tree.tokenSlice(var_decl.ast.mut_token + 1), name)) continue;
                const init_node = var_decl.ast.init_node.unwrap() orelse return false;
                return isRootedAtImport(tree, @intFromEnum(init_node), depth_left - 1);
            }
            return false;
        },
        else => return false,
    }
}

fn expectCall(declarations: []const u8, call: []const u8, expected: bool) !void {
    const allocator = std.testing.allocator;
    const source = try std.fmt.allocPrintSentinel(allocator, "{s}\nfn caller() void {{ _ = {s}; }}", .{ declarations, call }, 0);
    defer allocator.free(source);
    var tree = try compat.parseAst(allocator, source);
    defer tree.deinit(allocator);
    try std.testing.expectEqual(@as(usize, 0), tree.errors.len);

    const tags = tree.nodes.items(.tag);
    var node = tags.len;
    while (node > 0) {
        node -= 1;
        if (!call_resolver.isCallNode(tags[node])) continue;
        std.testing.expectEqual(expected, callYieldsOptionalUnderError(&tree, @intCast(node))) catch |err| {
            std.debug.print("declarations: {s}\ncall: {s}\n", .{ declarations, call });
            return err;
        };
        return;
    }
    return error.TestUnexpectedResult;
}

test "callYieldsOptionalUnderError needs an optional under the error union" {
    try expectCall("fn find() !?u8 { return null; }", "find()", true);
    try expectCall("fn find() error{Failed}!?u8 { return null; }", "find()", true);
    try expectCall("fn find(comptime T: type) anyerror!?T { return null; }", "find(u8)", true);
    try expectCall("const S = struct { fn find(self: S) !?u8 { _ = self; return null; } };", "s.find()", true);
    try expectCall("const S = struct { fn find() !?u8 { return null; } };", "S.find()", true);

    try expectCall("fn find() !u8 { return 1; }", "find()", false);
    try expectCall("fn find() ?u8 { return null; }", "find()", false);
    try expectCall("fn find() !?u8 { return null; }", "search()", false);
    try expectCall("const Optional = ?u8;\nfn find() !Optional { return null; }", "find()", false);
}

test "callYieldsOptionalUnderError needs every declaration of the name to agree" {
    const two_methods =
        \\const A = struct { fn find(self: A) !?u8 { _ = self; return null; } };
        \\const B = struct { fn find(self: B) !u8 { _ = self; return 1; } };
    ;
    try expectCall(two_methods, "x.find()", false);
}

test "callYieldsOptionalUnderError skips a call through an imported namespace" {
    const declarations =
        \\const other = @import("other.zig");
        \\const io = other.io;
        \\fn find() !?u8 { return null; }
    ;
    try expectCall(declarations, "other.find()", false);
    try expectCall(declarations, "other.nested.find()", false);
    try expectCall(declarations, "io.find()", false);
    try expectCall(declarations, "@import(\"other.zig\").find()", false);
    try expectCall(declarations, "local.find()", true);
}
