//! Syntactic checks for where control goes after an expression.

const std = @import("std");
const compat = @import("../compat.zig");
const type_exprs = @import("type_exprs.zig");
const Ast = std.zig.Ast;

/// True for an expression, such as a `catch` handler, that leaves the enclosing code on every path:
/// an exit statement, `unreachable`, `@panic(...)`, `@trap()`, or a block, `if` or `switch` that
/// ends in them. A labeled block is rejected, because a `break` to its label yields a value.
pub fn neverYieldsValue(tree: *const Ast, node: u32) bool {
    return leaves(tree, node, .jumps_leave);
}

/// True for an expression after which the function does not go on: it returns, or it asserts
/// that it is not reached. A `break` or a `continue` goes on in the function.
pub fn neverGoesOn(tree: *const Ast, node: u32) bool {
    return leaves(tree, node, .jumps_go_on);
}

const Jumps = enum { jumps_leave, jumps_go_on };

fn leaves(tree: *const Ast, node: u32, jumps: Jumps) bool {
    const tags = tree.nodes.items(.tag);

    switch (tags[node]) {
        .@"return", .unreachable_literal => return true,
        .@"break", .@"continue" => return jumps == .jumps_leave,
        .grouped_expression => return leaves(tree, @intFromEnum(tree.nodes.items(.data)[node].node_and_token[0]), jumps),
        .builtin_call, .builtin_call_comma, .builtin_call_two, .builtin_call_two_comma => {
            const name = type_exprs.builtinCallName(tree, node) orelse return false;
            return std.mem.eql(u8, name, "@panic") or std.mem.eql(u8, name, "@trap");
        },
        .block, .block_semicolon, .block_two, .block_two_semicolon => {
            const brace_token = tree.nodes.items(.main_token)[node];
            if (brace_token > 0 and tree.tokens.items(.tag)[brace_token - 1] == .colon) return false;

            var buf: [2]Ast.Node.Index = undefined;
            const statements = tree.blockStatements(&buf, @enumFromInt(node)) orelse return false;
            if (statements.len == 0) return false;
            return leaves(tree, @intFromEnum(statements[statements.len - 1]), jumps);
        },
        .@"if", .if_simple => {
            const full = tree.fullIf(@enumFromInt(node)) orelse return false;
            const else_node = full.ast.else_expr.unwrap() orelse return false;
            return leaves(tree, @intFromEnum(full.ast.then_expr), jumps) and
                leaves(tree, @intFromEnum(else_node), jumps);
        },
        .@"switch", .switch_comma => {
            const full = tree.switchFull(@enumFromInt(node));
            for (full.ast.cases) |case_node| {
                const case = tree.fullSwitchCase(case_node) orelse return false;
                if (!leaves(tree, @intFromEnum(case.ast.target_expr), jumps)) return false;
            }
            return full.ast.cases.len > 0;
        },
        else => return false,
    }
}

fn expectHandler(handler: []const u8, expected: bool) !void {
    const allocator = std.testing.allocator;
    const source = try std.fmt.allocPrintSentinel(allocator, "fn f() void {{ x = g() catch {s}; }}", .{handler}, 0);
    defer allocator.free(source);
    var tree = try compat.parseAst(allocator, source);
    defer tree.deinit(allocator);
    try std.testing.expectEqual(@as(usize, 0), tree.errors.len);

    for (tree.nodes.items(.tag), 0..) |tag, node| {
        if (tag != .@"catch") continue;
        const handler_node = @intFromEnum(tree.nodes.items(.data)[node].node_and_node[1]);
        std.testing.expectEqual(expected, neverYieldsValue(&tree, handler_node)) catch |err| {
            std.debug.print("handler: {s}\n", .{handler});
            return err;
        };
        return;
    }
    return error.NoCatchInSource;
}

test "neverYieldsValue accepts handlers that leave on every path" {
    for ([_][]const u8{
        "return",
        "continue",
        "break",
        "break :outer 1",
        "unreachable",
        "(return)",
        "@panic(\"oom\")",
        "{ log(); return; }",
        "|err| { if (err == error.A) break :outer 1; return; }",
        "|err| switch (err) { error.A => return, else => unreachable }",
        "if (c) return else break",
    }) |handler| try expectHandler(handler, true);
}

test "neverYieldsValue rejects handlers that can yield a value" {
    for ([_][]const u8{
        "null",
        "{}",
        "{ log(); }",
        "blk: { log(); break :blk null; }",
        "blk: { if (c) break :blk null; return; }",
        "|err| switch (err) { error.A => null, else => return }",
        "if (c) return else null",
    }) |handler| try expectHandler(handler, false);
}
