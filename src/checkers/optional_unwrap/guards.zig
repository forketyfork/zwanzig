const std = @import("std");
const compat = @import("../../compat.zig");
const ast_walk = @import("../../ast_walk.zig");
const call_utils = @import("../../analysis/call_utils.zig");
const control_flow = @import("../../analysis/control_flow.zig");
const fn_results = @import("../../analysis/fn_results.zig");
const ids = @import("../../ids.zig");

pub fn isGuardedByLazyInit(
    tree: *const std.zig.Ast,
    unwrap_node: u32,
    unwrapped_var: u32,
    parent_map: []const u32,
) bool {
    const tags = tree.nodes.items(.tag);
    const datas = tree.nodes.items(.data);
    const main_tokens = tree.nodes.items(.main_token);
    const token_starts = tree.tokens.items(.start);

    // Find the containing block
    var node = unwrap_node;
    var block_node: ?u32 = null;
    var depth: u32 = 0;

    while (node < parent_map.len and depth < 64) : (depth += 1) {
        const parent = parent_map[node];
        if (parent == 0 or parent >= tags.len) break;

        if (ast_walk.isBlockTag(tags[parent])) {
            block_node = parent;
            break;
        }
        node = parent;
    }

    const block = block_node orelse return false;

    // Scan the block for lazy init pattern
    const reassignment: Reassignment = .{ .tree = tree, .var_node = unwrapped_var, .unwrap_node = unwrap_node, .parent_map = parent_map };
    return scanBlockForLazyInit(reassignment, block, tags, datas, main_tokens, token_starts);
}

fn scanBlockForLazyInit(
    reassignment: Reassignment,
    block: u32,
    tags: []const std.zig.Ast.Node.Tag,
    datas: []const std.zig.Ast.Node.Data,
    main_tokens: []const u32,
    token_starts: []const u32,
) bool {
    const tree = reassignment.tree;
    const unwrap_node = reassignment.unwrap_node;
    const unwrapped_var = reassignment.var_node;
    if (block >= tags.len) return false;

    // Get position of the unwrap node
    if (unwrap_node >= main_tokens.len) return false;
    const unwrap_pos = token_starts[main_tokens[unwrap_node]];

    // Get statements from the block
    var stmts_buf: [ast_walk.max_block_statements]u32 = undefined;
    const stmt_count = ast_walk.getBlockStatements(tree, block, &stmts_buf) orelse return false;

    // Look for an if statement before the unwrap that initializes the variable
    for (stmts_buf[0..stmt_count], 0..) |stmt, index| {
        if (stmt >= tags.len) continue;
        if (stmt >= main_tokens.len) continue;

        const stmt_pos = token_starts[main_tokens[stmt]];

        // Only look at statements before the unwrap
        if (stmt_pos >= unwrap_pos) continue;

        // Check if this is an if statement
        if (tags[stmt] != .@"if" and tags[stmt] != .if_simple) continue;

        // Check if the condition is `var == null`
        const full = tree.fullIf(@enumFromInt(stmt)) orelse continue;
        const cond = @intFromEnum(full.ast.cond_expr);

        if (!checksNull(tree, cond, unwrapped_var)) continue;

        // Check if the then branch assigns to the variable
        const then_expr = @intFromEnum(full.ast.then_expr);
        if (assignsToVariable(tree, then_expr, unwrapped_var, tags, datas) and
            !reassignment.inStatements(stmts_buf[index + 1 .. stmt_count]))
        {
            return true;
        }
    }

    return false;
}

fn assignsToVariable(
    tree: *const std.zig.Ast,
    node: u32,
    var_node: u32,
    tags: []const std.zig.Ast.Node.Tag,
    datas: []const std.zig.Ast.Node.Data,
) bool {
    if (node >= tags.len) return false;

    switch (tags[node]) {
        .assign => {
            const lhs = @intFromEnum(datas[node].node_and_node[0]);
            const rhs = @intFromEnum(datas[node].node_and_node[1]);
            return sameVariable(tree, lhs, var_node) and !removesOnlyTheError(tree, rhs);
        },
        .block, .block_semicolon => {
            const extra = datas[node].extra_range;
            const start: usize = @intFromEnum(extra.start);
            const end: usize = @intFromEnum(extra.end);
            for (start..end) |i| {
                const stmt = tree.extra_data[i];
                if (assignsToVariable(tree, stmt, var_node, tags, datas)) {
                    return true;
                }
            }
            return false;
        },
        .block_two, .block_two_semicolon => {
            const opt_nodes = datas[node].opt_node_and_opt_node;
            if (opt_nodes[0].unwrap()) |n| {
                if (assignsToVariable(tree, @intFromEnum(n), var_node, tags, datas)) {
                    return true;
                }
            }
            if (opt_nodes[1].unwrap()) |n| {
                if (assignsToVariable(tree, @intFromEnum(n), var_node, tags, datas)) {
                    return true;
                }
            }
            return false;
        },
        else => return false,
    }
}

pub fn isGuardedByEarlyExit(
    tree: *const std.zig.Ast,
    unwrap_node: u32,
    unwrapped_var: u32,
    parent_map: []const u32,
) bool {
    const tags = tree.nodes.items(.tag);
    const datas = tree.nodes.items(.data);
    const main_tokens = tree.nodes.items(.main_token);
    const token_starts = tree.tokens.items(.start);

    // Find the containing block (could be loop body or function body)
    var node = unwrap_node;
    var block_node: ?u32 = null;
    var depth: u32 = 0;

    while (node < parent_map.len and depth < 64) : (depth += 1) {
        const parent = parent_map[node];
        if (parent == 0 or parent >= tags.len) break;

        if (ast_walk.isBlockTag(tags[parent])) {
            block_node = parent;
            break;
        }
        node = parent;
    }

    const block = block_node orelse return false;

    // Scan the block for early exit pattern
    var flag_budget: u32 = NullProof.flag_expansions;
    const proof: NullProof = .{ .tree = tree, .var_node = unwrapped_var, .unwrap_node = unwrap_node, .parent_map = parent_map, .flag_budget = &flag_budget };
    return scanBlockForEarlyExit(proof, block, tags, datas, main_tokens, token_starts);
}

pub fn isGuardedBySwitchNullCase(
    tree: *const std.zig.Ast,
    unwrap_node: u32,
    unwrapped_var: u32,
    parent_map: []const u32,
) bool {
    const tags = tree.nodes.items(.tag);
    const datas = tree.nodes.items(.data);
    const main_tokens = tree.nodes.items(.main_token);
    const token_starts = tree.tokens.items(.start);

    // Find the containing block (could be loop body or function body)
    var node = unwrap_node;
    var block_node: ?u32 = null;
    var depth: u32 = 0;

    while (node < parent_map.len and depth < 64) : (depth += 1) {
        const parent = parent_map[node];
        if (parent == 0 or parent >= tags.len) break;

        if (ast_walk.isBlockTag(tags[parent])) {
            block_node = parent;
            break;
        }
        node = parent;
    }

    const block = block_node orelse return false;

    const reassignment: Reassignment = .{ .tree = tree, .var_node = unwrapped_var, .unwrap_node = unwrap_node, .parent_map = parent_map };
    return scanBlockForSwitchNullCase(reassignment, block, tags, datas, main_tokens, token_starts);
}

fn scanBlockForEarlyExit(
    proof: NullProof,
    block: u32,
    tags: []const std.zig.Ast.Node.Tag,
    datas: []const std.zig.Ast.Node.Data,
    main_tokens: []const u32,
    token_starts: []const u32,
) bool {
    const tree = proof.tree;
    const unwrap_node = proof.unwrap_node;
    if (block >= tags.len) return false;

    // Get position of the unwrap node
    if (unwrap_node >= main_tokens.len) return false;
    const unwrap_pos = token_starts[main_tokens[unwrap_node]];

    // Get statements from the block
    var stmts_buf: [ast_walk.max_block_statements]u32 = undefined;
    const stmt_count = ast_walk.getBlockStatements(tree, block, &stmts_buf) orelse return false;

    // Look for an if statement before the unwrap that exits on null
    for (stmts_buf[0..stmt_count], 0..) |stmt, index| {
        if (stmt >= tags.len) continue;
        if (stmt >= main_tokens.len) continue;

        const stmt_pos = token_starts[main_tokens[stmt]];

        // Only look at statements before the unwrap
        if (stmt_pos >= unwrap_pos) continue;

        // Check if this is an if statement
        if (tags[stmt] != .@"if" and tags[stmt] != .if_simple) continue;

        // The guard protects the code after the statement, not the statement itself.
        if (unwrap_pos <= token_starts[tree.lastToken(@enumFromInt(stmt))]) continue;

        // Check that a false condition implies the variable is not null
        const full = tree.fullIf(@enumFromInt(stmt)) orelse continue;
        const cond = @intFromEnum(full.ast.cond_expr);

        if (!impliesNotNullWhen(proof, cond, false)) continue;

        // Check if the then branch is an early exit (continue, break, return)
        const then_expr = @intFromEnum(full.ast.then_expr);
        if (isEarlyExitExpr(tree, then_expr, tags, datas) and
            !proof.reassignment().inStatements(stmts_buf[index + 1 .. stmt_count]))
        {
            return true;
        }
    }

    return false;
}

fn scanBlockForSwitchNullCase(
    reassignment: Reassignment,
    block: u32,
    tags: []const std.zig.Ast.Node.Tag,
    datas: []const std.zig.Ast.Node.Data,
    main_tokens: []const u32,
    token_starts: []const u32,
) bool {
    const tree = reassignment.tree;
    const unwrap_node = reassignment.unwrap_node;
    const unwrapped_var = reassignment.var_node;
    if (block >= tags.len) return false;

    if (unwrap_node >= main_tokens.len) return false;
    const unwrap_pos = token_starts[main_tokens[unwrap_node]];

    var stmts_buf: [ast_walk.max_block_statements]u32 = undefined;
    const stmt_count = ast_walk.getBlockStatements(tree, block, &stmts_buf) orelse return false;

    for (stmts_buf[0..stmt_count], 0..) |stmt, index| {
        if (stmt >= tags.len) continue;
        if (stmt >= main_tokens.len) continue;

        const stmt_pos = token_starts[main_tokens[stmt]];
        if (stmt_pos >= unwrap_pos) continue;

        if (tags[stmt] != .@"switch" and tags[stmt] != .switch_comma) continue;

        const full_switch = tree.switchFull(@enumFromInt(stmt));
        const cond = @intFromEnum(full_switch.ast.condition);
        if (!sameVariable(tree, cond, unwrapped_var)) continue;

        if (switchHasNullCaseEarlyExit(tree, stmt, tags, datas) and
            !reassignment.inStatements(stmts_buf[index + 1 .. stmt_count]))
        {
            return true;
        }
    }

    return false;
}

fn switchHasNullCaseEarlyExit(
    tree: *const std.zig.Ast,
    switch_node: u32,
    tags: []const std.zig.Ast.Node.Tag,
    datas: []const std.zig.Ast.Node.Data,
) bool {
    const full_switch = tree.switchFull(@enumFromInt(switch_node));
    for (full_switch.ast.cases) |case_node| {
        const full_case = tree.fullSwitchCase(case_node) orelse continue;
        if (!caseHasNullValue(tree, full_case)) continue;

        const target_expr = @intFromEnum(full_case.ast.target_expr);
        if (isEarlyExitExpr(tree, target_expr, tags, datas)) {
            return true;
        }
    }

    return false;
}

fn caseHasNullValue(
    tree: *const std.zig.Ast,
    full_case: std.zig.Ast.full.SwitchCase,
) bool {
    for (full_case.ast.values) |value| {
        if (isNullIdentifier(tree, @intFromEnum(value))) {
            return true;
        }
    }
    return false;
}

fn isEarlyExitExpr(
    tree: *const std.zig.Ast,
    node: u32,
    tags: []const std.zig.Ast.Node.Tag,
    datas: []const std.zig.Ast.Node.Data,
) bool {
    if (node >= tags.len) return false;

    return switch (tags[node]) {
        .@"continue", .@"break", .@"return" => true,
        // Handle blocks that contain a single early exit statement
        .block, .block_semicolon => {
            const extra = datas[node].extra_range;
            const start: usize = @intFromEnum(extra.start);
            const end: usize = @intFromEnum(extra.end);
            if (end > start) {
                // Check if any statement in the block is an early exit
                for (start..end) |i| {
                    const stmt = tree.extra_data[i];
                    if (stmt < tags.len) {
                        switch (tags[stmt]) {
                            .@"continue", .@"break", .@"return" => return true,
                            else => {},
                        }
                    }
                }
            }
            return false;
        },
        .block_two, .block_two_semicolon => {
            const opt_nodes = datas[node].opt_node_and_opt_node;
            if (opt_nodes[0].unwrap()) |n| {
                const n_idx = @intFromEnum(n);
                if (n_idx < tags.len) {
                    switch (tags[n_idx]) {
                        .@"continue", .@"break", .@"return" => return true,
                        else => {},
                    }
                }
            }
            if (opt_nodes[1].unwrap()) |n| {
                const n_idx = @intFromEnum(n);
                if (n_idx < tags.len) {
                    switch (tags[n_idx]) {
                        .@"continue", .@"break", .@"return" => return true,
                        else => {},
                    }
                }
            }
            return false;
        },
        else => false,
    };
}

pub fn isGuardedByPriorAssignment(
    tree: *const std.zig.Ast,
    unwrap_node: u32,
    unwrapped_var: u32,
    parent_map: []const u32,
) bool {
    const tags = tree.nodes.items(.tag);
    const datas = tree.nodes.items(.data);
    const main_tokens = tree.nodes.items(.main_token);
    const token_starts = tree.tokens.items(.start);

    // Find the containing block
    var node = unwrap_node;
    var block_node: ?u32 = null;
    var depth: u32 = 0;

    while (node < parent_map.len and depth < 64) : (depth += 1) {
        const parent = parent_map[node];
        if (parent == 0 or parent >= tags.len) break;

        if (ast_walk.isBlockTag(tags[parent])) {
            block_node = parent;
            break;
        }
        node = parent;
    }

    const block = block_node orelse return false;

    const reassignment: Reassignment = .{ .tree = tree, .var_node = unwrapped_var, .unwrap_node = unwrap_node, .parent_map = parent_map };
    return scanBlockForPriorAssignment(reassignment, block, tags, datas, main_tokens, token_starts);
}

fn scanBlockForPriorAssignment(
    reassignment: Reassignment,
    block: u32,
    tags: []const std.zig.Ast.Node.Tag,
    datas: []const std.zig.Ast.Node.Data,
    main_tokens: []const u32,
    token_starts: []const u32,
) bool {
    const tree = reassignment.tree;
    const unwrap_node = reassignment.unwrap_node;
    if (block >= tags.len) return false;

    if (unwrap_node >= main_tokens.len) return false;
    const unwrap_token = main_tokens[unwrap_node];

    // Get statements from the block
    var stmts_buf: [ast_walk.max_block_statements]u32 = undefined;
    const stmt_count = ast_walk.getBlockStatements(tree, block, &stmts_buf) orelse return false;

    // Only the last assignment that ends before the unwrap decides, so start from the statement
    // closest to the unwrap and work backwards. A statement that holds the unwrap, as
    // `x = x.? + 1`, assigns after it.
    var i: usize = stmt_count;
    while (i > 0) {
        i -= 1;
        const stmt = stmts_buf[i];
        if (stmt >= tags.len) continue;
        if (tree.lastToken(@enumFromInt(stmt)) >= unwrap_token) continue;
        if (tags[stmt] != .assign) continue;

        const lhs = @intFromEnum(datas[stmt].node_and_node[0]);
        const rhs = @intFromEnum(datas[stmt].node_and_node[1]);
        if (!sameVariable(tree, lhs, reassignment.var_node)) continue;

        const stmt_pos = token_starts[main_tokens[stmt]];
        const assigns_non_null = isTakenAsNonNull(tree, rhs) or
            // The RHS is an identifier that was initialized via `try` or `orelse` with an exit
            isNonNullIdentifier(tree, rhs, block, stmt_pos, tags, datas, main_tokens, token_starts);
        return assigns_non_null and !reassignment.inStatements(stmts_buf[i + 1 .. stmt_count]);
    }

    return false;
}

/// True for a value that the guards take as not null when it is assigned to an optional.
fn isTakenAsNonNull(tree: *const std.zig.Ast, value_node: u32) bool {
    const tags = tree.nodes.items(.tag);
    const datas = tree.nodes.items(.data);
    if (value_node >= tags.len) return false;

    return switch (tags[value_node]) {
        .@"orelse" => isOrelseWithEarlyExit(value_node, tags, datas),
        // The statement after a `try` runs only on success, and a `catch` that never yields a
        // value works as `try`
        .@"try", .@"catch" => leavesOnError(tree, value_node) and !removesOnlyTheError(tree, value_node),
        .number_literal, .char_literal, .string_literal, .multiline_string_literal, .enum_literal => true,
        .grouped_expression => isTakenAsNonNull(tree, @intFromEnum(datas[value_node].node_and_token[0])),
        else => false,
    };
}

/// True for `try a` and for `a catch <handler>` with a handler that never yields a value: the code
/// goes on only with the value of `a`.
fn leavesOnError(tree: *const std.zig.Ast, value_node: u32) bool {
    return switch (tree.nodes.items(.tag)[value_node]) {
        .@"try" => true,
        .@"catch" => control_flow.neverYieldsValue(tree, @intFromEnum(tree.nodes.items(.data)[value_node].node_and_node[1])),
        else => false,
    };
}

/// True for `try f()` and `f() catch <exit>` when the file declares `f` with an optional under
/// the error union, as `fn f() !?T`: the value that is left can be null.
fn removesOnlyTheError(tree: *const std.zig.Ast, value_node: u32) bool {
    const tags = tree.nodes.items(.tag);
    const datas = tree.nodes.items(.data);
    if (value_node >= tags.len) return false;

    return switch (tags[value_node]) {
        .grouped_expression => removesOnlyTheError(tree, @intFromEnum(datas[value_node].node_and_token[0])),
        .@"try" => fn_results.callYieldsOptionalUnderError(tree, @intFromEnum(datas[value_node].node)),
        .@"catch" => leavesOnError(tree, value_node) and
            fn_results.callYieldsOptionalUnderError(tree, @intFromEnum(datas[value_node].node_and_node[0])),
        else => false,
    };
}

fn isOrelseWithEarlyExit(
    node: u32,
    tags: []const std.zig.Ast.Node.Tag,
    datas: []const std.zig.Ast.Node.Data,
) bool {
    if (node >= tags.len) return false;

    // Check for orelse expression
    if (tags[node] != .@"orelse") return false;

    // The RHS of orelse is in data[1]
    const rhs = @intFromEnum(datas[node].node_and_node[1]);
    if (rhs >= tags.len) return false;

    // Check if the RHS is an early exit
    return switch (tags[rhs]) {
        .@"return" => true,
        .@"break" => true,
        .@"continue" => true,
        // Also handle error_value for `orelse return error.Foo`
        .error_value => true,
        else => false,
    };
}

fn isNonNullIdentifier(
    tree: *const std.zig.Ast,
    node: u32,
    block: u32,
    use_pos: u32,
    tags: []const std.zig.Ast.Node.Tag,
    datas: []const std.zig.Ast.Node.Data,
    main_tokens: []const u32,
    token_starts: []const u32,
) bool {
    if (node >= tags.len) return false;

    // The node must be an identifier
    if (tags[node] != .identifier) return false;

    // Get the identifier's token text
    const ident_token = main_tokens[node];
    const ident_text = tree.tokenSlice(ident_token);

    // Scan the block for a prior declaration of this identifier with `try` or `orelse`
    var stmts_buf: [ast_walk.max_block_statements]u32 = undefined;
    const stmt_count = ast_walk.getBlockStatements(tree, block, &stmts_buf) orelse return false;

    for (0..stmt_count) |idx| {
        const stmt = stmts_buf[idx];
        if (stmt >= tags.len or stmt >= main_tokens.len) continue;

        const stmt_pos = token_starts[main_tokens[stmt]];
        if (stmt_pos >= use_pos) break; // Only look at statements before the use

        // Check for var decls: `var x = ...` or `const x = ...`
        if (tags[stmt] == .simple_var_decl or tags[stmt] == .local_var_decl or
            tags[stmt] == .aligned_var_decl)
        {
            // Use fullVarDecl to get the name token and init node
            const full = tree.fullVarDecl(@enumFromInt(stmt)) orelse continue;
            const name_token = full.ast.mut_token + 1;
            const token_tags = tree.tokens.items(.tag);
            if (name_token >= token_tags.len or token_tags[name_token] != .identifier) continue;
            const decl_name = tree.tokenSlice(name_token);
            if (std.mem.eql(u8, decl_name, ident_text)) {
                const init_node = @intFromEnum(full.ast.init_node);
                if (init_node != 0 and init_node < tags.len) {
                    if (tags[init_node] == .@"try") {
                        return !removesOnlyTheError(tree, init_node);
                    }
                    // Check for orelse with early exit
                    if (isOrelseWithEarlyExit(init_node, tags, datas)) {
                        return true;
                    }
                }
            }
        }
    }

    return false;
}

pub fn isGuardedByMethodCallWithCatch(
    tree: *const std.zig.Ast,
    unwrap_node: u32,
    unwrapped_var: u32,
    parent_map: []const u32,
    fn_node: ids.AstNodeId,
) bool {
    const tags = tree.nodes.items(.tag);
    const datas = tree.nodes.items(.data);
    const main_tokens = tree.nodes.items(.main_token);
    const token_starts = tree.tokens.items(.start);

    // First, check if the unwrapped variable is a field access on self (e.g., self.texture)
    if (unwrapped_var >= tags.len) return false;
    if (tags[unwrapped_var] != .field_access) return false;

    // Get the object being accessed and the field name
    const obj = @intFromEnum(datas[unwrapped_var].node_and_token[0]);
    const field_token = datas[unwrapped_var].node_and_token[1];
    const field_name = tree.tokenSlice(field_token);

    // Check if the object is `self`
    if (obj >= tags.len) return false;
    if (tags[obj] != .identifier) return false;
    const obj_name = tree.tokenSlice(main_tokens[obj]);
    if (!std.mem.eql(u8, obj_name, "self")) return false;

    // Find the containing block
    var node = unwrap_node;
    var block_node: ?u32 = null;
    var depth: u32 = 0;

    while (node < parent_map.len and depth < 64) : (depth += 1) {
        const parent = parent_map[node];
        if (parent == 0 or parent >= tags.len) break;

        if (ast_walk.isBlockTag(tags[parent])) {
            block_node = parent;
            break;
        }
        node = parent;
    }

    const block = block_node orelse return false;

    // Scan for method calls with catch before the unwrap
    const reassignment: Reassignment = .{ .tree = tree, .var_node = unwrapped_var, .unwrap_node = unwrap_node, .parent_map = parent_map };
    return scanBlockForMethodCallWithCatch(reassignment, block, field_name, tags, datas, main_tokens, token_starts, fn_node);
}

fn scanBlockForMethodCallWithCatch(
    reassignment: Reassignment,
    block: u32,
    field_name: []const u8,
    tags: []const std.zig.Ast.Node.Tag,
    datas: []const std.zig.Ast.Node.Data,
    main_tokens: []const u32,
    token_starts: []const u32,
    fn_node: ids.AstNodeId,
) bool {
    const tree = reassignment.tree;
    const unwrap_node = reassignment.unwrap_node;
    if (block >= tags.len) return false;

    // Get position of the unwrap node
    if (unwrap_node >= main_tokens.len) return false;
    const unwrap_pos = token_starts[main_tokens[unwrap_node]];

    // Get statements from the block
    var stmts_buf: [ast_walk.max_block_statements]u32 = undefined;
    const stmt_count = ast_walk.getBlockStatements(tree, block, &stmts_buf) orelse return false;

    // Look for catch expressions before the unwrap
    for (stmts_buf[0..stmt_count], 0..) |stmt, index| {
        if (stmt >= tags.len) continue;
        if (stmt >= main_tokens.len) continue;

        const stmt_pos = token_starts[main_tokens[stmt]];

        // Only look at statements before the unwrap
        if (stmt_pos >= unwrap_pos) continue;

        // Check if this is a catch expression with early exit handler
        if (tags[stmt] != .@"catch") continue;

        // Get the operand and handler
        const operand = @intFromEnum(datas[stmt].node_and_node[0]);
        const handler = @intFromEnum(datas[stmt].node_and_node[1]);

        // Check if handler is an early exit (return, break, continue)
        if (!isEarlyExitExpr(tree, handler, tags, datas)) continue;

        // Check if operand is a method call on self
        if (!isMethodCallOnSelf(tree, operand, tags, datas, main_tokens)) continue;

        // Get method name
        const method_name = getMethodNameFromCall(tree, operand, tags, datas) orelse continue;

        // Use interprocedural analysis to check if the method assigns to the field
        if (methodAssignsToField(tree, method_name, field_name, fn_node) and
            !reassignment.inStatements(stmts_buf[index + 1 .. stmt_count]))
        {
            return true;
        }
    }

    return false;
}

fn isMethodCallOnSelf(
    tree: *const std.zig.Ast,
    call_node: u32,
    tags: []const std.zig.Ast.Node.Tag,
    datas: []const std.zig.Ast.Node.Data,
    main_tokens: []const u32,
) bool {
    if (call_node >= tags.len) return false;

    if (!call_utils.isCallNode(tags[call_node])) {
        return false;
    }

    // Get the callee
    var call_buf: [1]std.zig.Ast.Node.Index = undefined;
    const full_call = tree.fullCall(&call_buf, @enumFromInt(call_node)) orelse return false;
    const callee = @intFromEnum(full_call.ast.fn_expr);

    // Check if callee is a field access on self
    if (callee >= tags.len) return false;
    if (tags[callee] != .field_access) return false;

    const obj = @intFromEnum(datas[callee].node_and_token[0]);
    if (obj >= tags.len) return false;
    if (tags[obj] != .identifier) return false;
    const obj_name = tree.tokenSlice(main_tokens[obj]);
    return std.mem.eql(u8, obj_name, "self");
}

fn getMethodNameFromCall(
    tree: *const std.zig.Ast,
    call_node: u32,
    tags: []const std.zig.Ast.Node.Tag,
    datas: []const std.zig.Ast.Node.Data,
) ?[]const u8 {
    if (call_node >= tags.len) return null;

    if (!call_utils.isCallNode(tags[call_node])) {
        return null;
    }

    // Get the callee
    var call_buf: [1]std.zig.Ast.Node.Index = undefined;
    const full_call = tree.fullCall(&call_buf, @enumFromInt(call_node)) orelse return null;
    const callee = @intFromEnum(full_call.ast.fn_expr);

    if (callee >= tags.len) return null;
    if (tags[callee] != .field_access) return null;

    // Get the method name
    const field_token = datas[callee].node_and_token[1];
    return tree.tokenSlice(field_token);
}

fn methodAssignsToField(
    tree: *const std.zig.Ast,
    method_name: []const u8,
    field_name: []const u8,
    fn_node: ids.AstNodeId,
) bool {
    const tags = tree.nodes.items(.tag);
    const datas = tree.nodes.items(.data);
    const main_tokens = tree.nodes.items(.main_token);

    // Scan function declarations in the file to find matching method
    for (0..tags.len) |i| {
        if (tags[i] != .fn_decl) continue;

        // Get function name from proto
        const fn_proto_idx = @intFromEnum(datas[i].node_and_node[0]);
        if (fn_proto_idx >= tags.len) continue;
        const proto_tag = tags[fn_proto_idx];

        var buf: [1]std.zig.Ast.Node.Index = undefined;
        const proto = switch (proto_tag) {
            .fn_proto => tree.fnProto(@enumFromInt(fn_proto_idx)),
            .fn_proto_simple => tree.fnProtoSimple(&buf, @enumFromInt(fn_proto_idx)),
            .fn_proto_one => tree.fnProtoOne(&buf, @enumFromInt(fn_proto_idx)),
            .fn_proto_multi => tree.fnProtoMulti(@enumFromInt(fn_proto_idx)),
            else => null,
        } orelse continue;

        if (proto.name_token) |name_tok| {
            const fn_name = tree.tokenSlice(name_tok);
            if (!std.mem.eql(u8, fn_name, method_name)) continue;

            // Avoid self-recursion (don't use current function as guard)
            if (i == ids.astIndex(fn_node)) continue;

            // Check if function body assigns to self.field_name
            if (bodyAssignsToSelfField(tree, @intCast(i), field_name, tags, datas, main_tokens)) {
                return true;
            }
        }
    }

    return false;
}

fn bodyAssignsToSelfField(
    tree: *const std.zig.Ast,
    fn_decl: u32,
    field_name: []const u8,
    tags: []const std.zig.Ast.Node.Tag,
    datas: []const std.zig.Ast.Node.Data,
    main_tokens: []const u32,
) bool {
    // Find the body node
    if (fn_decl >= tags.len) return false;
    const fn_data = datas[fn_decl].node_and_node;
    const body = @intFromEnum(fn_data[1]);
    if (body == 0) return false;

    // Traverse the body looking for assignments to self.field_name
    var stack: [256]u32 = undefined;
    var stack_len: usize = 0;
    stack[stack_len] = body;
    stack_len += 1;

    while (stack_len > 0) {
        stack_len -= 1;
        const node = stack[stack_len];
        if (node >= tags.len) continue;

        if (tags[node] == .assign) {
            const lhs = @intFromEnum(datas[node].node_and_node[0]);
            if (isSelfFieldAccess(tree, lhs, field_name, tags, datas, main_tokens)) {
                return true;
            }
        }

        // Push children based on node type
        switch (tags[node]) {
            .block, .block_semicolon => {
                const extra = datas[node].extra_range;
                const start: usize = @intFromEnum(extra.start);
                const end: usize = @intFromEnum(extra.end);
                for (start..end) |i| {
                    const child = tree.extra_data[i];
                    if (stack_len < stack.len) {
                        stack[stack_len] = child;
                        stack_len += 1;
                    }
                }
            },
            .block_two, .block_two_semicolon => {
                const opt_nodes = datas[node].opt_node_and_opt_node;
                if (opt_nodes[0].unwrap()) |n| {
                    if (stack_len < stack.len) {
                        stack[stack_len] = @intFromEnum(n);
                        stack_len += 1;
                    }
                }
                if (opt_nodes[1].unwrap()) |n| {
                    if (stack_len < stack.len) {
                        stack[stack_len] = @intFromEnum(n);
                        stack_len += 1;
                    }
                }
            },
            .@"if", .if_simple => {
                const full_if = tree.fullIf(@enumFromInt(node)) orelse continue;
                if (stack_len < stack.len) {
                    stack[stack_len] = @intFromEnum(full_if.ast.then_expr);
                    stack_len += 1;
                }
                if (full_if.ast.else_expr.unwrap()) |else_node| {
                    if (stack_len < stack.len) {
                        stack[stack_len] = @intFromEnum(else_node);
                        stack_len += 1;
                    }
                }
            },
            else => {},
        }
    }

    return false;
}

fn isSelfFieldAccess(
    tree: *const std.zig.Ast,
    node: u32,
    field_name: []const u8,
    tags: []const std.zig.Ast.Node.Tag,
    datas: []const std.zig.Ast.Node.Data,
    main_tokens: []const u32,
) bool {
    if (node >= tags.len) return false;
    if (tags[node] != .field_access) return false;

    const obj = @intFromEnum(datas[node].node_and_token[0]);
    const field_token = datas[node].node_and_token[1];

    if (obj >= tags.len or tags[obj] != .identifier) return false;
    const obj_name = tree.tokenSlice(main_tokens[obj]);
    if (!std.mem.eql(u8, obj_name, "self")) return false;

    const name = tree.tokenSlice(field_token);
    return std.mem.eql(u8, name, field_name);
}

pub fn isGuardedByLabeledBlockInvariant(
    tree: *const std.zig.Ast,
    unwrap_node: u32,
    unwrapped_var: u32,
    parent_map: []const u32,
) bool {
    const tags = tree.nodes.items(.tag);
    const datas = tree.nodes.items(.data);
    const main_tokens = tree.nodes.items(.main_token);
    const token_starts = tree.tokens.items(.start);

    const if_node = findEnclosingIfForUnwrap(tree, unwrap_node, parent_map, tags) orelse return false;
    const full_if = tree.fullIf(@enumFromInt(if_node)) orelse return false;
    const cond_node = @intFromEnum(full_if.ast.cond_expr);
    if (cond_node >= tags.len or tags[cond_node] != .identifier) return false;

    const cond_token = main_tokens[cond_node];
    const cond_name = tree.tokenSlice(cond_token);

    const block_node = findContainingBlock(tree, if_node, parent_map, tags) orelse return false;
    const if_pos = token_starts[main_tokens[if_node]];

    var stmts_buf: [ast_walk.max_block_statements]u32 = undefined;
    const stmt_count = ast_walk.getBlockStatements(tree, block_node, &stmts_buf) orelse return false;

    for (0..stmt_count) |idx| {
        const stmt = stmts_buf[idx];
        if (stmt >= tags.len or stmt >= main_tokens.len) continue;

        const stmt_pos = token_starts[main_tokens[stmt]];
        if (stmt_pos >= if_pos) break;

        if (isGuardFlagAssignment(tree, stmt, cond_name, unwrapped_var, tags, datas, main_tokens)) {
            const reassignment: Reassignment = .{ .tree = tree, .var_node = unwrapped_var, .unwrap_node = unwrap_node, .parent_map = parent_map };
            return !reassignment.inStatements(stmts_buf[idx + 1 .. stmt_count]);
        }
    }

    return false;
}

fn findEnclosingIfForUnwrap(
    tree: *const std.zig.Ast,
    unwrap_node: u32,
    parent_map: []const u32,
    tags: []const std.zig.Ast.Node.Tag,
) ?u32 {
    var node = unwrap_node;
    var depth: u32 = 0;

    while (node < parent_map.len and depth < 64) : (depth += 1) {
        const parent = parent_map[node];
        if (parent == 0 or parent >= tags.len) break;

        if (tags[parent] == .@"if" or tags[parent] == .if_simple) {
            const full_if = tree.fullIf(@enumFromInt(parent)) orelse return null;
            if (isInSubtree(tree, @intFromEnum(full_if.ast.then_expr), unwrap_node)) {
                return parent;
            }
        }

        node = parent;
    }

    return null;
}

fn findContainingBlock(
    tree: *const std.zig.Ast,
    node: u32,
    parent_map: []const u32,
    tags: []const std.zig.Ast.Node.Tag,
) ?u32 {
    _ = tree;
    var current = node;
    var depth: u32 = 0;

    while (current < parent_map.len and depth < 64) : (depth += 1) {
        const parent = parent_map[current];
        if (parent == 0 or parent >= tags.len) break;

        switch (tags[parent]) {
            .block, .block_semicolon, .block_two, .block_two_semicolon => return parent,
            else => {},
        }

        current = parent;
    }

    return null;
}

fn isGuardFlagAssignment(
    tree: *const std.zig.Ast,
    stmt: u32,
    flag_name: []const u8,
    unwrapped_var: u32,
    tags: []const std.zig.Ast.Node.Tag,
    datas: []const std.zig.Ast.Node.Data,
    main_tokens: []const u32,
) bool {
    if (stmt >= tags.len) return false;

    switch (tags[stmt]) {
        .simple_var_decl, .local_var_decl, .aligned_var_decl => {
            const full = tree.fullVarDecl(@enumFromInt(stmt)) orelse return false;
            const name_token = full.ast.mut_token + 1;
            const token_tags = tree.tokens.items(.tag);
            if (name_token >= token_tags.len or token_tags[name_token] != .identifier) return false;

            const decl_name = tree.tokenSlice(name_token);
            if (!std.mem.eql(u8, decl_name, flag_name)) return false;

            const init_node = @intFromEnum(full.ast.init_node);
            if (init_node == 0 or init_node >= tags.len) return false;
            return isLabeledBlockGuardExpr(tree, init_node, unwrapped_var, tags, datas);
        },
        .assign => {
            const lhs = @intFromEnum(datas[stmt].node_and_node[0]);
            const rhs = @intFromEnum(datas[stmt].node_and_node[1]);
            if (lhs >= tags.len or rhs >= tags.len) return false;
            if (tags[lhs] != .identifier) return false;
            const lhs_name = tree.tokenSlice(main_tokens[lhs]);
            if (!std.mem.eql(u8, lhs_name, flag_name)) return false;
            return isLabeledBlockGuardExpr(tree, rhs, unwrapped_var, tags, datas);
        },
        else => return false,
    }
}

fn isLabeledBlockGuardExpr(
    tree: *const std.zig.Ast,
    node: u32,
    unwrapped_var: u32,
    tags: []const std.zig.Ast.Node.Tag,
    datas: []const std.zig.Ast.Node.Data,
) bool {
    if (node >= tags.len) return false;

    return switch (tags[node]) {
        .block, .block_semicolon, .block_two, .block_two_semicolon => subtreeHasNullGuardBreak(tree, node, unwrapped_var, tags, datas),
        else => false,
    };
}

fn subtreeHasNullGuardBreak(
    tree: *const std.zig.Ast,
    root: u32,
    unwrapped_var: u32,
    tags: []const std.zig.Ast.Node.Tag,
    datas: []const std.zig.Ast.Node.Data,
) bool {
    const Visitor = struct {
        stop: bool = false,
        unwrapped_var: u32,
        tags: []const std.zig.Ast.Node.Tag,
        datas: []const std.zig.Ast.Node.Data,

        const Self = @This();

        pub fn visit(self: *Self, inner_tree: *const std.zig.Ast, node: u32, tag: std.zig.Ast.Node.Tag) !void {
            if (self.stop) return;

            switch (tag) {
                .@"orelse" => {
                    const pair = self.datas[node].node_and_node;
                    const lhs = @intFromEnum(pair[0]);
                    const rhs = @intFromEnum(pair[1]);
                    if (sameVariable(inner_tree, lhs, self.unwrapped_var) and
                        isBreakWithFalseAndLabel(inner_tree, rhs, self.tags, self.datas))
                    {
                        self.stop = true;
                        return;
                    }
                },
                .@"if", .if_simple => {
                    const full_if = inner_tree.fullIf(@enumFromInt(node)) orelse return;
                    const cond = @intFromEnum(full_if.ast.cond_expr);
                    if (checksNull(inner_tree, cond, self.unwrapped_var)) {
                        const then_expr = @intFromEnum(full_if.ast.then_expr);
                        if (subtreeHasBreakFalseLabel(inner_tree, then_expr, self.tags, self.datas)) {
                            self.stop = true;
                            return;
                        }
                    }
                },
                else => {},
            }
        }
    };

    var visitor = Visitor{ .unwrapped_var = unwrapped_var, .tags = tags, .datas = datas };
    ast_walk.walk(Visitor, tree, root, &visitor) catch return false;
    return visitor.stop;
}

fn subtreeHasBreakFalseLabel(
    tree: *const std.zig.Ast,
    root: u32,
    tags: []const std.zig.Ast.Node.Tag,
    datas: []const std.zig.Ast.Node.Data,
) bool {
    const Visitor = struct {
        stop: bool = false,
        tags: []const std.zig.Ast.Node.Tag,
        datas: []const std.zig.Ast.Node.Data,

        const Self = @This();

        pub fn visit(self: *Self, inner_tree: *const std.zig.Ast, node: u32, tag: std.zig.Ast.Node.Tag) !void {
            if (self.stop) return;
            if (tag != .@"break") return;

            if (isBreakWithFalseAndLabel(inner_tree, node, self.tags, self.datas)) {
                self.stop = true;
            }
        }
    };

    var visitor = Visitor{ .tags = tags, .datas = datas };
    ast_walk.walk(Visitor, tree, root, &visitor) catch return false;
    return visitor.stop;
}

fn isBreakWithFalseAndLabel(
    tree: *const std.zig.Ast,
    node: u32,
    tags: []const std.zig.Ast.Node.Tag,
    datas: []const std.zig.Ast.Node.Data,
) bool {
    if (node >= tags.len) return false;
    if (tags[node] != .@"break") return false;

    const break_data = datas[node].opt_token_and_opt_node;
    const break_label_token = break_data[0].unwrap() orelse return false;
    if (break_label_token >= tree.tokens.items(.tag).len) return false;

    const value_node = break_data[1].unwrap() orelse return false;
    const value_idx = @intFromEnum(value_node);
    if (value_idx >= tags.len) return false;
    if (tags[value_idx] != .identifier) return false;

    const value_name = tree.tokenSlice(tree.nodes.items(.main_token)[value_idx]);
    return std.mem.eql(u8, value_name, "false");
}

test "labeled block invariant guard" {
    const allocator = std.testing.allocator;
    const source =
        \\const Terminal = struct {
        \\    value: u32,
        \\};
        \\
        \\const Session = struct {
        \\    terminal: ?Terminal = null,
        \\};
        \\
        \\pub fn handleEvent(session: Session) bool {
        \\    const should_forward = blk: {
        \\        const terminal = session.terminal orelse break :blk false;
        \\        break :blk terminal.value > 0;
        \\    };
        \\
        \\    if (should_forward) {
        \\        const terminal = session.terminal.?;
        \\        return terminal.value > 10;
        \\    }
        \\    return false;
        \\}
    ;

    var tree = try compat.parseAst(allocator, source);
    defer tree.deinit(allocator);

    const tags = tree.nodes.items(.tag);
    const datas = tree.nodes.items(.data);

    var fn_node: u32 = 0;
    for (tags, 0..) |tag, idx| {
        if (tag == .fn_decl) {
            fn_node = @intCast(idx);
            break;
        }
    }
    try std.testing.expect(fn_node != 0);

    const parent_map = try allocator.alloc(u32, tags.len);
    defer allocator.free(parent_map);
    @memset(parent_map, 0);
    ast_walk.fillParentMap(&tree, fn_node, parent_map);

    var unwrap_node: u32 = 0;
    for (tags, 0..) |tag, idx| {
        if (tag != .unwrap_optional) continue;
        if (idx == fn_node) continue;
        if (idx >= parent_map.len) continue;
        if (parent_map[idx] == 0) continue;
        unwrap_node = @intCast(idx);
        break;
    }
    try std.testing.expect(unwrap_node != 0);

    const unwrapped_var = @intFromEnum(datas[unwrap_node].node_and_token[0]);
    const main_tokens = tree.nodes.items(.main_token);
    const token_starts = tree.tokens.items(.start);

    const if_node = findEnclosingIfForUnwrap(&tree, unwrap_node, parent_map, tags) orelse
        return error.TestUnexpectedResult;
    const full_if = tree.fullIf(@enumFromInt(if_node)) orelse return error.TestUnexpectedResult;
    const cond_node = @intFromEnum(full_if.ast.cond_expr);
    try std.testing.expect(cond_node < tags.len);
    try std.testing.expect(tags[cond_node] == .identifier);

    const cond_name = tree.tokenSlice(main_tokens[cond_node]);
    const block_node = findContainingBlock(&tree, if_node, parent_map, tags) orelse
        return error.TestUnexpectedResult;
    const if_pos = token_starts[main_tokens[if_node]];

    var stmts_buf: [ast_walk.max_block_statements]u32 = undefined;
    const stmt_count = ast_walk.getBlockStatements(&tree, block_node, &stmts_buf) orelse
        return error.TestUnexpectedResult;
    var found_assignment = false;
    for (0..stmt_count) |idx| {
        const stmt = stmts_buf[idx];
        if (stmt >= tags.len or stmt >= main_tokens.len) continue;
        const stmt_pos = token_starts[main_tokens[stmt]];
        if (stmt_pos >= if_pos) break;
        if (isGuardFlagAssignment(&tree, stmt, cond_name, unwrapped_var, tags, datas, main_tokens)) {
            found_assignment = true;
            break;
        }
    }
    try std.testing.expect(found_assignment);
    try std.testing.expect(isGuardedByLabeledBlockInvariant(&tree, unwrap_node, unwrapped_var, parent_map));
}

pub fn isGuardedByShortCircuit(
    tree: *const std.zig.Ast,
    unwrap_node: u32,
    unwrapped_var: u32,
    parent_map: []const u32,
) bool {
    const tags = tree.nodes.items(.tag);
    const datas = tree.nodes.items(.data);
    var flag_budget: u32 = NullProof.flag_expansions;
    const proof: NullProof = .{ .tree = tree, .var_node = unwrapped_var, .unwrap_node = unwrap_node, .parent_map = parent_map, .flag_budget = &flag_budget };

    var node = unwrap_node;
    var depth: u32 = 0;

    while (node < parent_map.len and depth < 64) : (depth += 1) {
        const parent = parent_map[node];
        if (parent == 0 or parent >= tags.len) break;

        // The right operand of `and` runs only when the left one is true, that of `or` only when
        // the left one is false. The left operand runs first and is not protected.
        if ((tags[parent] == .bool_and or tags[parent] == .bool_or) and
            @intFromEnum(datas[parent].node_and_node[1]) == node)
        {
            const left = @intFromEnum(datas[parent].node_and_node[0]);
            if (impliesNotNullWhen(proof, left, tags[parent] == .bool_and) and !proof.reassignment().inNode(node)) {
                return true;
            }
        }

        // Check for ternary if expression
        if (tags[parent] == .@"if" or tags[parent] == .if_simple) {
            const full_if = tree.fullIf(@enumFromInt(parent)) orelse break;
            const cond = @intFromEnum(full_if.ast.cond_expr);

            // If the unwrap is in the then branch, condition should check non-null
            const then_node = @intFromEnum(full_if.ast.then_expr);
            if (isInSubtree(tree, then_node, unwrap_node)) {
                if (impliesNotNullWhen(proof, cond, true) and !proof.reassignment().inNode(then_node)) {
                    return true;
                }
            }

            // If the unwrap is in the else branch, condition should check null
            if (full_if.ast.else_expr.unwrap()) |else_node| {
                if (isInSubtree(tree, @intFromEnum(else_node), unwrap_node)) {
                    if (impliesNotNullWhen(proof, cond, false) and !proof.reassignment().inNode(@intFromEnum(else_node))) {
                        return true;
                    }
                }
            }
        }

        node = parent;
    }

    return false;
}

fn isInSubtree(tree: *const std.zig.Ast, root_node: u32, target_node: u32) bool {
    if (root_node == target_node) return true;
    const tags = tree.nodes.items(.tag);
    if (root_node >= tags.len) return false;

    const Visitor = struct {
        stop: bool = false,
        target: u32,

        const Self = @This();

        pub fn visit(self: *Self, _: *const std.zig.Ast, node: u32, _: std.zig.Ast.Node.Tag) !void {
            if (self.stop) return;
            if (node == self.target) {
                self.stop = true;
            }
        }
    };

    var visitor = Visitor{ .target = target_node };
    ast_walk.walk(Visitor, tree, root_node, &visitor) catch return false;
    return visitor.stop;
}

fn checksNull(tree: *const std.zig.Ast, cond_node: u32, var_node: u32) bool {
    return nonNullWhen(tree, cond_node, var_node) == false;
}

/// What a guard condition has to prove, and where the unwrap that it guards sits.
const NullProof = struct {
    tree: *const std.zig.Ast,
    var_node: u32,
    unwrap_node: u32,
    parent_map: []const u32,
    /// Flags that the proof may still look through. Flags can be built from flags, and a flag
    /// that proves nothing is reported, so the budget bounds the work for adversarial sources.
    flag_budget: *u32,

    const flag_expansions = 32;

    fn reassignment(self: NullProof) Reassignment {
        return .{ .tree = self.tree, .var_node = self.var_node, .unwrap_node = self.unwrap_node, .parent_map = self.parent_map };
    }
};

/// True when `cond_node` evaluating to `truth` means that the unwrapped variable is not null.
fn impliesNotNullWhen(proof: NullProof, cond_node: u32, truth: bool) bool {
    const tree = proof.tree;
    const tags = tree.nodes.items(.tag);
    const datas = tree.nodes.items(.data);

    if (cond_node >= tags.len) return false;

    return switch (tags[cond_node]) {
        .bool_and, .bool_or => blk: {
            const lhs = @intFromEnum(datas[cond_node].node_and_node[0]);
            const rhs = @intFromEnum(datas[cond_node].node_and_node[1]);
            // `and` is true, and `or` is false, only when both operands have that value; otherwise
            // only one of them is known to.
            const both_operands_have_the_value = (tags[cond_node] == .bool_and) == truth;
            if (both_operands_have_the_value) {
                break :blk impliesNotNullWhen(proof, lhs, truth) or impliesNotNullWhen(proof, rhs, truth);
            }
            break :blk impliesNotNullWhen(proof, lhs, truth) and impliesNotNullWhen(proof, rhs, truth);
        },
        .grouped_expression => impliesNotNullWhen(proof, @intFromEnum(datas[cond_node].node_and_token[0]), truth),
        .bool_not => impliesNotNullWhen(proof, @intFromEnum(datas[cond_node].node), !truth),
        .equal_equal, .bang_equal => nonNullWhen(tree, cond_node, proof.var_node) == truth,
        .identifier => if (constFlagInitializer(proof, cond_node)) |initializer|
            impliesNotNullWhen(proof, initializer, truth)
        else
            false,
        else => false,
    };
}

/// Looks for an assignment that can give the unwrapped variable a new value between a null check
/// and the unwrap: one to the variable itself, or one to a variable that holds it, as `box = other`
/// for `box.value`. Such an assignment voids the check. An assignment of a value that the guards
/// take as not null does not, and neither does one that is followed by a `return` before the code
/// reaches the unwrap, as in a handler that cleans up and returns.
const Reassignment = struct {
    tree: *const std.zig.Ast,
    var_node: u32,
    unwrap_node: u32,
    parent_map: []const u32,

    /// For the statements that follow the check in its block.
    fn inStatements(self: Reassignment, stmts: []const u32) bool {
        for (stmts) |stmt| {
            if (self.inNode(stmt)) return true;
        }
        return false;
    }

    /// For code that runs after the check: a statement, a branch or an operand.
    fn inNode(self: Reassignment, root: u32) bool {
        const tree = self.tree;
        const unwrap_token = tree.nodes.items(.main_token)[self.unwrap_node];
        if (tree.firstToken(@enumFromInt(root)) > unwrap_token) return false;

        var finder: Finder = .{ .var_node = self.var_node, .unwrap_token = unwrap_token, .parent_map = self.parent_map, .root = root };
        if (tree.lastToken(@enumFromInt(root)) >= unwrap_token) {
            if (self.outermostLoopUpTo(root)) |loop| {
                finder.loop_first_token = tree.firstToken(@enumFromInt(loop));
                finder.loop_last_token = tree.lastToken(@enumFromInt(loop));
            }
        }
        ast_walk.walk(Finder, tree, root, &finder) catch |err| switch (err) {};
        return finder.found;
    }

    /// The outermost loop around the unwrap that is `root` or inside it.
    fn outermostLoopUpTo(self: Reassignment, root: u32) ?u32 {
        const tags = self.tree.nodes.items(.tag);
        var outermost: ?u32 = null;
        var node = self.unwrap_node;
        var depth: usize = 0;
        while (depth < self.parent_map.len) : (depth += 1) {
            switch (tags[node]) {
                .@"while", .while_simple, .while_cont, .@"for", .for_simple => outermost = node,
                else => {},
            }
            if (node == root) break;
            node = self.parent_map[node];
            if (node == 0) break;
        }
        return outermost;
    }

    const Finder = struct {
        var_node: u32,
        unwrap_token: u32,
        parent_map: []const u32,
        root: u32,
        /// The tokens of the loop around the unwrap. An assignment in it also runs before the
        /// unwrap of the next iteration, wherever it is. Empty when there is no such loop.
        loop_first_token: u32 = 1,
        loop_last_token: u32 = 0,
        found: bool = false,
        stop: bool = false,

        pub fn visit(self: *Finder, tree: *const std.zig.Ast, node: u32, tag: std.zig.Ast.Node.Tag) error{}!void {
            switch (tag) {
                .assign => {
                    const lhs, const rhs = tree.nodes.items(.data)[node].node_and_node;
                    if (sameVariable(tree, @intFromEnum(lhs), self.var_node)) {
                        if (isTakenAsNonNull(tree, @intFromEnum(rhs))) return;
                    } else if (!holdsVariable(tree, @intFromEnum(lhs), self.var_node)) return;
                },
                .assign_destructure => {
                    for (tree.assignDestructure(@enumFromInt(node)).ast.variables) |target| {
                        if (sameVariable(tree, @intFromEnum(target), self.var_node)) break;
                        if (holdsVariable(tree, @intFromEnum(target), self.var_node)) break;
                    } else return;
                },
                else => return,
            }
            // An assignment that holds the unwrap, as `x = x.? + 1`, assigns after it.
            const last_token = tree.lastToken(@enumFromInt(node));
            const in_loop = tree.firstToken(@enumFromInt(node)) >= self.loop_first_token and last_token <= self.loop_last_token;
            if (!in_loop and last_token >= self.unwrap_token) return;
            self.found = !self.returnsBeforeTheUnwrap(tree, node);
            self.stop = self.found;
        }

        /// True when a block around the assignment has a `return` after it and does not hold the
        /// unwrap: the function ends before the assigned value can reach the unwrap.
        fn returnsBeforeTheUnwrap(self: *const Finder, tree: *const std.zig.Ast, assign_node: u32) bool {
            const tags = tree.nodes.items(.tag);
            var child = assign_node;
            var depth: usize = 0;
            while (child != self.root and depth < self.parent_map.len) : (depth += 1) {
                const parent = self.parent_map[child];
                if (parent == 0) return false;
                defer child = parent;
                if (!ast_walk.isBlockTag(tags[parent])) continue;
                if (tree.firstToken(@enumFromInt(parent)) <= self.unwrap_token and
                    tree.lastToken(@enumFromInt(parent)) >= self.unwrap_token) return false;

                var stmts_buf: [ast_walk.max_block_statements]u32 = undefined;
                const stmt_count = ast_walk.getBlockStatements(tree, parent, &stmts_buf) orelse return false;
                const child_index = std.mem.indexOfScalar(u32, stmts_buf[0..stmt_count], child) orelse return false;
                for (stmts_buf[child_index + 1 .. stmt_count]) |stmt| {
                    if (tags[stmt] == .@"return") return true;
                }
            }
            return false;
        }
    };
};

/// The initializer of the `const` that `ident_node` names, when that `const` is declared in a block
/// around the unwrap and the unwrapped variable is not assigned between the declaration and the unwrap.
fn constFlagInitializer(proof: NullProof, ident_node: u32) ?u32 {
    const tree = proof.tree;
    const tags = tree.nodes.items(.tag);
    const main_tokens = tree.nodes.items(.main_token);
    const token_tags = tree.tokens.items(.tag);
    const token_starts = tree.tokens.items(.start);

    if (proof.flag_budget.* == 0) return null;
    proof.flag_budget.* -= 1;

    const name = tree.tokenSlice(main_tokens[ident_node]);
    const unwrap_pos = token_starts[main_tokens[proof.unwrap_node]];

    var node = proof.unwrap_node;
    var depth: usize = 0;
    while (node < proof.parent_map.len and depth < proof.parent_map.len) : (depth += 1) {
        const parent = proof.parent_map[node];
        if (parent == 0 or parent >= tags.len) return null;
        node = parent;
        if (!ast_walk.isBlockTag(tags[node])) continue;

        var stmts_buf: [ast_walk.max_block_statements]u32 = undefined;
        const stmt_count = ast_walk.getBlockStatements(tree, node, &stmts_buf) orelse return null;

        var declaration_index: ?usize = null;
        var initializer: u32 = 0;
        for (stmts_buf[0..stmt_count], 0..) |stmt, index| {
            if (token_starts[tree.lastToken(@enumFromInt(stmt))] >= unwrap_pos) break;
            const full = tree.fullVarDecl(@enumFromInt(stmt)) orelse continue;
            if (token_tags[full.ast.mut_token] != .keyword_const) continue;
            if (!std.mem.eql(u8, tree.tokenSlice(full.ast.mut_token + 1), name)) continue;
            const init_node = full.ast.init_node.unwrap() orelse continue;
            declaration_index = index;
            initializer = @intFromEnum(init_node);
        }

        const declared_at = declaration_index orelse continue;
        if (proof.reassignment().inStatements(stmts_buf[declared_at + 1 .. stmt_count])) return null;
        return initializer;
    }
    return null;
}

/// For `var == null` and `var != null`: the value of the comparison for which `var` is not null.
fn nonNullWhen(tree: *const std.zig.Ast, cond_node: u32, var_node: u32) ?bool {
    const tags = tree.nodes.items(.tag);
    const datas = tree.nodes.items(.data);

    if (cond_node >= tags.len) return null;

    const cond_tag = tags[cond_node];
    if (cond_tag != .equal_equal and cond_tag != .bang_equal) return null;

    const lhs = @intFromEnum(datas[cond_node].node_and_node[0]);
    const rhs = @intFromEnum(datas[cond_node].node_and_node[1]);

    const compares_var_with_null = (isNullIdentifier(tree, lhs) and sameVariable(tree, rhs, var_node)) or
        (isNullIdentifier(tree, rhs) and sameVariable(tree, lhs, var_node));
    if (!compares_var_with_null) return null;

    return cond_tag == .bang_equal;
}

fn isNullIdentifier(tree: *const std.zig.Ast, node: u32) bool {
    const tags = tree.nodes.items(.tag);
    const main_tokens = tree.nodes.items(.main_token);

    if (node >= tags.len) return false;
    if (tags[node] != .identifier) return false;

    const token = main_tokens[node];
    const name = tree.tokenSlice(token);
    return std.mem.eql(u8, name, "null");
}

/// True when an assignment to `target` gives `var_node` a new value because `var_node` is a part
/// of what is written: `box`, `box.*` and `box[i]` hold `box.value` and `box.inner.value`.
fn holdsVariable(tree: *const std.zig.Ast, target: u32, var_node: u32) bool {
    const tags = tree.nodes.items(.tag);
    const datas = tree.nodes.items(.data);

    // A write to the pointee or to an element of a variable changes a part of that variable.
    var written = target;
    while (true) {
        written = switch (tags[written]) {
            .grouped_expression => @intFromEnum(datas[written].node_and_token[0]),
            .deref => @intFromEnum(datas[written].node),
            .array_access => @intFromEnum(datas[written].node_and_node[0]),
            else => break,
        };
    }

    var holder = var_node;
    while (true) {
        holder = switch (tags[holder]) {
            .field_access, .grouped_expression, .unwrap_optional => @intFromEnum(datas[holder].node_and_token[0]),
            .deref => @intFromEnum(datas[holder].node),
            .array_access => @intFromEnum(datas[holder].node_and_node[0]),
            else => return false,
        };
        if (sameTokens(tree, written, holder)) return true;
    }
}

fn sameTokens(tree: *const std.zig.Ast, node1: u32, node2: u32) bool {
    const first1 = tree.firstToken(@enumFromInt(node1));
    const first2 = tree.firstToken(@enumFromInt(node2));
    const count = tree.lastToken(@enumFromInt(node1)) - first1 + 1;
    if (count != tree.lastToken(@enumFromInt(node2)) - first2 + 1) return false;

    for (0..count) |offset| {
        const index: u32 = @intCast(offset);
        if (!std.mem.eql(u8, tree.tokenSlice(first1 + index), tree.tokenSlice(first2 + index))) return false;
    }
    return true;
}

fn sameVariable(tree: *const std.zig.Ast, node1: u32, node2: u32) bool {
    const tags = tree.nodes.items(.tag);
    const datas = tree.nodes.items(.data);
    const main_tokens = tree.nodes.items(.main_token);

    if (node1 >= tags.len or node2 >= tags.len) return false;
    if (tags[node1] == .identifier and tags[node2] == .identifier) {
        const tok1 = main_tokens[node1];
        const tok2 = main_tokens[node2];
        if (tok1 >= tree.tokens.items(.tag).len or tok2 >= tree.tokens.items(.tag).len) return false;

        const name1 = tree.tokenSlice(tok1);
        const name2 = tree.tokenSlice(tok2);
        return std.mem.eql(u8, name1, name2);
    }

    if (tags[node1] == .field_access and tags[node2] == .field_access) {
        const base1 = @intFromEnum(datas[node1].node_and_token[0]);
        const base2 = @intFromEnum(datas[node2].node_and_token[0]);
        const field1 = datas[node1].node_and_token[1];
        const field2 = datas[node2].node_and_token[1];

        const name1 = tree.tokenSlice(field1);
        const name2 = tree.tokenSlice(field2);
        if (!std.mem.eql(u8, name1, name2)) return false;

        if (base1 >= tags.len or base2 >= tags.len) return false;
        if (tags[base1] != .identifier or tags[base2] != .identifier) return false;

        const base_tok1 = main_tokens[base1];
        const base_tok2 = main_tokens[base2];
        if (base_tok1 >= tree.tokens.items(.tag).len or base_tok2 >= tree.tokens.items(.tag).len) return false;

        const base_name1 = tree.tokenSlice(base_tok1);
        const base_name2 = tree.tokenSlice(base_tok2);
        return std.mem.eql(u8, base_name1, base_name2);
    }

    return false;
}
