//! An `errdefer` in a function that cannot return an error. It never runs, so the cleanup that
//! it promises does not happen.

const std = @import("std");
const compat = @import("../compat.zig");
const Rule = @import("../rule.zig").Rule;
const Source = @import("../source.zig").Source;
const Diagnostic = @import("../diagnostic.zig").Diagnostic;
const RuleError = @import("../rule.zig").RuleError;
const ast_walk = @import("../ast_walk.zig");

const Ast = std.zig.Ast;

pub const ErrdeferWithoutErrorRule = struct {
    pub const rule: Rule = .{
        .name = "errdefer-without-error",
        .checkFn = check,
    };

    fn check(src: *Source, allocator: std.mem.Allocator, diagnostics: *std.ArrayList(Diagnostic)) RuleError!void {
        const tree = try src.ast();
        if (tree.errors.len != 0) return;
        const tags = tree.nodes.items(.tag);
        if (std.mem.indexOfScalar(Ast.Node.Tag, tags, .@"errdefer") == null) return;

        const parent_map = try ast_walk.buildParentMap(allocator, tree);
        defer allocator.free(parent_map);
        const file = try src.semantics();

        for (tags, 0..) |tag, i| {
            if (tag != .@"errdefer") continue;
            // `errdefer comptime unreachable;` states that no error follows, which is right here.
            if (isUnreachable(tree, compat.errdeferData(tree.nodes.items(.data)[i]).body_node)) continue;
            const function = enclosingFunction(tags, parent_map, @intCast(i)) orelse continue;

            var buffer: [1]Ast.Node.Index = undefined;
            const proto = tree.fullFnProto(&buffer, @enumFromInt(function)) orelse continue;
            const return_type = proto.ast.return_type.unwrap() orelse continue;
            // `!T` is an error union whose `!` is not a part of the type expression.
            if (tree.tokenTag(tree.firstToken(return_type) - 1) == .bang) continue;
            if (!file.expr(@intFromEnum(return_type)).cannotHoldError()) continue;

            const diagnostic = try Diagnostic.init(
                allocator,
                src.getFilePath(),
                rule.name,
                .warning,
                "errdefer never runs: the function cannot return an error",
                try src.tokenRange(tree.nodes.items(.main_token)[i]),
            );
            try diagnostics.append(allocator, diagnostic);
        }
    }

    /// The innermost function around `node`. Null inside a `test` or `comptime` block.
    fn enclosingFunction(tags: []const Ast.Node.Tag, parent_map: []const u32, node: u32) ?u32 {
        var current = parent_map[node];
        while (current != 0) : (current = parent_map[current]) {
            switch (tags[current]) {
                .fn_decl => return current,
                .test_decl => return null,
                else => {},
            }
        }
        return null;
    }

    fn isUnreachable(tree: *const Ast, node: Ast.Node.Index) bool {
        return switch (tree.nodeTag(node)) {
            .unreachable_literal => true,
            .@"comptime" => isUnreachable(tree, tree.nodeData(node).node),
            else => false,
        };
    }
};
