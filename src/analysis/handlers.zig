//! Tells whether the author of an error handler or of a deferred block handled the case on
//! purpose: a comment gives the reason, or the handler keeps the error, or it asserts that the
//! error does not happen.

const std = @import("std");
const bindings_mod = @import("../bindings.zig");
const control_flow = @import("control_flow.zig");
const CommentIterator = @import("../comments.zig").CommentIterator;

const Ast = std.zig.Ast;
const Bindings = bindings_mod.Bindings;

/// True when a comment lies between `first_token` and the end of `node`, such as inside an
/// empty block.
pub fn hasComment(tree: *const Ast, first_token: Ast.TokenIndex, node: Ast.Node.Index) bool {
    const last_token = tree.lastToken(node);
    const start = tree.tokenStart(first_token);
    const end = tree.tokenStart(last_token) + tree.tokenSlice(last_token).len;
    var comments: CommentIterator = .init(tree.source[start..end]);
    return comments.next() != null;
}

/// True when the handler of the `catch` at `catch_node` was written on purpose.
pub fn isHandledOnPurpose(
    allocator: std.mem.Allocator,
    tree: *const Ast,
    bindings: *const Bindings,
    catch_node: Ast.Node.Index,
) std.mem.Allocator.Error!bool {
    const handler = tree.nodeData(catch_node).node_and_node[1];
    const catch_token = tree.nodeMainToken(catch_node);
    if (hasComment(tree, catch_token, handler)) return true;
    if (control_flow.endsInFailure(tree, @intFromEnum(handler)) and !jumpsOut(tree, handler)) return true;
    return usesError(allocator, tree, bindings, catch_token, handler);
}

/// True for a handler that is one value or one jump, such as `null`, `0` or `continue`, which
/// states the outcome where the call is. A `switch` or an `if` is one when each of its branches
/// is, or ends in a failure. A block, an assignment and a loop are statements.
pub fn isStatedDefault(tree: *const Ast, node: Ast.Node.Index) bool {
    switch (tree.nodeTag(node)) {
        .block,
        .block_semicolon,
        .block_two,
        .block_two_semicolon,
        .assign,
        .assign_mul,
        .assign_div,
        .assign_mod,
        .assign_add,
        .assign_sub,
        .assign_shl,
        .assign_shl_sat,
        .assign_shr,
        .assign_bit_and,
        .assign_bit_xor,
        .assign_bit_or,
        .assign_mul_wrap,
        .assign_add_wrap,
        .assign_sub_wrap,
        .assign_mul_sat,
        .assign_add_sat,
        .assign_sub_sat,
        .assign_destructure,
        .@"while",
        .while_simple,
        .while_cont,
        .@"for",
        .for_simple,
        => return false,
        .@"comptime" => return isStatedDefault(tree, tree.nodeData(node).node),
        .grouped_expression => return isStatedDefault(tree, tree.nodeData(node).node_and_token[0]),
        .@"if", .if_simple => {
            const full = tree.fullIf(node) orelse return false;
            const else_node = full.ast.else_expr.unwrap() orelse return false;
            return isDefaultBranch(tree, full.ast.then_expr) and isDefaultBranch(tree, else_node);
        },
        .@"switch", .switch_comma => {
            for (tree.switchFull(node).ast.cases) |case_node| {
                const case = tree.fullSwitchCase(case_node) orelse return false;
                if (!isDefaultBranch(tree, case.ast.target_expr)) return false;
            }
            return true;
        },
        else => return true,
    }
}

fn isDefaultBranch(tree: *const Ast, node: Ast.Node.Index) bool {
    if (control_flow.endsInFailure(tree, @intFromEnum(node)) and !jumpsOut(tree, node)) return true;
    return isStatedDefault(tree, node);
}

/// True when a `break` or a `continue` of the handler has its target outside of it.
fn jumpsOut(tree: *const Ast, handler: Ast.Node.Index) bool {
    const first = tree.firstToken(handler);
    const last = tree.lastToken(handler);
    for (tree.nodes.items(.tag), 0..) |tag, i| {
        if (tag != .@"break" and tag != .@"continue") continue;
        const node: Ast.Node.Index = @enumFromInt(i);
        const token = tree.nodeMainToken(node);
        if (token < first or token > last) continue;
        if (tree.tokenTag(token + 1) == .colon) {
            if (!declaresLabel(tree, first, token, tree.tokenSlice(token + 2))) return true;
        } else if (!isInLoop(tree, first, token)) return true;
    }
    return false;
}

/// True when a block, a loop or a `switch` between the two tokens has the label `name`.
fn declaresLabel(tree: *const Ast, first: Ast.TokenIndex, end: Ast.TokenIndex, name: []const u8) bool {
    var token = first;
    while (token + 1 < end) : (token += 1) {
        if (tree.tokenTag(token) != .identifier or tree.tokenTag(token + 1) != .colon) continue;
        // `break :name` and `continue :name` use a label.
        if (token > 0 and tree.tokenTag(token - 1) == .colon) continue;
        if (std.mem.eql(u8, tree.tokenSlice(token), name)) return true;
    }
    return false;
}

/// True when `token` lies in a loop that starts at or after `first`.
fn isInLoop(tree: *const Ast, first: Ast.TokenIndex, token: Ast.TokenIndex) bool {
    for (tree.nodes.items(.tag), 0..) |tag, i| {
        switch (tag) {
            .@"while", .while_simple, .while_cont, .@"for", .for_simple => {},
            else => continue,
        }
        const node: Ast.Node.Index = @enumFromInt(i);
        if (tree.firstToken(node) >= first and token > tree.firstToken(node) and token <= tree.lastToken(node)) return true;
    }
    return false;
}

/// True when the handler reads the error as a value: stores it, returns it or passes it on. A
/// `switch` or a comparison only chooses what to do, and `_ = err;` drops it.
fn usesError(
    allocator: std.mem.Allocator,
    tree: *const Ast,
    bindings: *const Bindings,
    catch_token: Ast.TokenIndex,
    handler: Ast.Node.Index,
) std.mem.Allocator.Error!bool {
    if (tree.tokenTag(catch_token + 1) != .pipe) return false;

    const first = tree.firstToken(handler);
    const last = tree.lastToken(handler);
    // The captures that hold the error: the one of the `catch`, and those that a prong of a
    // `switch` on it gives.
    var errors: std.ArrayList(Ast.TokenIndex) = .empty;
    defer errors.deinit(allocator);
    try errors.append(allocator, catch_token + 2);
    // Identifiers that only choose or drop.
    var mere_reads: std.AutoHashMapUnmanaged(Ast.Node.Index, void) = .empty;
    defer mere_reads.deinit(allocator);

    // From the last node to the first: a `switch` comes after the ones inside it, and the
    // captures of its prongs must be known there.
    var index = tree.nodes.len;
    while (index > 0) {
        index -= 1;
        const node: Ast.Node.Index = @enumFromInt(index);
        const tag = tree.nodeTag(node);
        switch (tag) {
            .@"switch", .switch_comma, .equal_equal, .bang_equal, .assign => {},
            else => continue,
        }
        const main_token = tree.nodeMainToken(node);
        if (main_token < first or main_token > last) continue;
        switch (tag) {
            .@"switch", .switch_comma => {
                const full = tree.switchFull(node);
                const condition = unwrapped(tree, full.ast.condition);
                try mere_reads.put(allocator, condition, {});
                if (!isError(tree, bindings, condition, errors.items)) continue;
                for (full.ast.cases) |case_node| {
                    const case = tree.fullSwitchCase(case_node) orelse continue;
                    if (case.payload_token) |payload| try errors.append(allocator, payload);
                }
            },
            .equal_equal, .bang_equal => {
                const lhs, const rhs = tree.nodeData(node).node_and_node;
                try mere_reads.put(allocator, unwrapped(tree, lhs), {});
                try mere_reads.put(allocator, unwrapped(tree, rhs), {});
            },
            .assign => {
                const lhs, const rhs = tree.nodeData(node).node_and_node;
                if (tree.nodeTag(lhs) != .identifier or !std.mem.eql(u8, tree.tokenSlice(tree.nodeMainToken(lhs)), "_")) continue;
                var dropped = unwrapped(tree, rhs);
                if (tree.nodeTag(dropped) == .address_of) dropped = unwrapped(tree, tree.nodeData(dropped).node);
                try mere_reads.put(allocator, dropped, {});
            },
            else => unreachable,
        }
    }

    for (tree.nodes.items(.tag), 0..) |tag, i| {
        if (tag != .identifier) continue;
        const node: Ast.Node.Index = @enumFromInt(i);
        const token = tree.nodeMainToken(node);
        if (token < first or token > last or mere_reads.contains(node)) continue;
        if (isError(tree, bindings, node, errors.items)) return true;
    }
    return false;
}

fn unwrapped(tree: *const Ast, node: Ast.Node.Index) Ast.Node.Index {
    var current = node;
    while (tree.nodeTag(current) == .grouped_expression) current = tree.nodeData(current).node_and_token[0];
    return current;
}

fn isError(tree: *const Ast, bindings: *const Bindings, node: Ast.Node.Index, errors: []const Ast.TokenIndex) bool {
    if (tree.nodeTag(node) != .identifier) return false;
    const decl = bindings.decl(bindings.resolve(@intFromEnum(node)) orelse return false);
    return std.mem.indexOfScalar(Ast.TokenIndex, errors, decl.name_token) != null;
}
