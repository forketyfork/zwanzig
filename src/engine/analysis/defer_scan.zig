const std = @import("std");
const compat = @import("../../compat.zig");
const Cfg = @import("../../cfg.zig").Cfg;
const ProgramState = @import("../state.zig").ProgramState;
const EngineError = @import("../base.zig").EngineError;

pub fn mixin(comptime _Engine: type) type {
    return struct {
        const Scope = struct {
            block: u32,
            on_error_only: bool,
            /// No condition decides whether the code runs.
            is_certain: bool = true,

            fn conditional(self: Scope) Scope {
                return .{ .block = self.block, .on_error_only = self.on_error_only, .is_certain = false };
            }
        };

        /// Records which resources the `defer` or `errdefer` releases at the end of its block.
        pub fn recordPendingReleases(self: *_Engine, state: *ProgramState, defer_node: u32, current_cfg: *const Cfg) EngineError!void {
            const src = self.source orelse return;
            const tree = try src.ast();
            const node: std.zig.Ast.Node.Index = @enumFromInt(defer_node);
            const on_error_only = tree.nodeTag(node) == .@"errdefer";
            const body_node = @intFromEnum(if (on_error_only) compat.errdeferData(tree.nodeData(node)).body_node else tree.nodeData(node).node);
            const parent_map = try self.getParentMap(tree);
            const block = findEnclosingBlock(tree.nodes.items(.tag), parent_map, defer_node) orelse return;
            try scanDeferredBody(self, state, body_node, current_cfg, .{ .block = block, .on_error_only = on_error_only });
        }

        fn scanDeferredBody(
            self: *_Engine,
            state: *ProgramState,
            node: u32,
            current_cfg: *const Cfg,
            scope: Scope,
        ) EngineError!void {
            const src = self.source orelse return;
            const tree = src.ast() catch return;
            const tags = tree.nodes.items(.tag);
            const datas = tree.nodes.items(.data);

            if (node == 0 or node >= tags.len) return;

            switch (tags[node]) {
                .assign => try scanDeferredBody(self, state, @intFromEnum(datas[node].node_and_node[1]), current_cfg, scope),
                .@"catch" => {
                    const operand, const handler = datas[node].node_and_node;
                    var on_error = try state.clone(self.allocator);
                    defer on_error.deinit();
                    try scanDeferredBody(self, state, @intFromEnum(operand), current_cfg, scope);
                    try scanDeferredBody(self, &on_error, @intFromEnum(handler), current_cfg, scope.conditional());
                    try state.adoptPendingReleases(&on_error);
                },
                .block, .block_semicolon, .block_two, .block_two_semicolon => {
                    var statements: []const u32 = &.{};
                    var scratch_buf: [2]u32 = undefined;

                    switch (tags[node]) {
                        .block, .block_semicolon => {
                            const extra_range = datas[node].extra_range;
                            const start = @intFromEnum(extra_range.start);
                            const end = @intFromEnum(extra_range.end);
                            statements = tree.extra_data[start..end];
                        },
                        .block_two, .block_two_semicolon => {
                            const opt_nodes = datas[node].opt_node_and_opt_node;
                            var count: usize = 0;
                            if (opt_nodes[0].unwrap()) |n| {
                                scratch_buf[count] = @intFromEnum(n);
                                count += 1;
                            }
                            if (opt_nodes[1].unwrap()) |n| {
                                scratch_buf[count] = @intFromEnum(n);
                                count += 1;
                            }
                            statements = scratch_buf[0..count];
                        },
                        else => {},
                    }

                    // A `break` can leave the block before the release.
                    const has_label = tree.tokenTag(tree.nodeMainToken(@enumFromInt(node)) - 1) == .colon;
                    for (statements) |stmt| {
                        try scanDeferredBody(self, state, stmt, current_cfg, if (has_label) scope.conditional() else scope);
                    }
                },
                .@"if", .if_simple => {
                    const full_if = tree.fullIf(@enumFromInt(node)) orelse return;
                    try pendingReleasesIn(self, state, @intFromEnum(full_if.ast.cond_expr), current_cfg, scope);
                    var in_else = try state.clone(self.allocator);
                    defer in_else.deinit();
                    if (full_if.payload_token) |tok| {
                        try _Engine.payloads.bindPayloadAlias(self, state, tok, @intFromEnum(full_if.ast.cond_expr), current_cfg);
                        try scanDeferredBody(self, state, @intFromEnum(full_if.ast.then_expr), current_cfg, scope.conditional());
                        try state.resetRegion(_Engine.payloads.payloadVar(self, tok));
                    } else {
                        try scanDeferredBody(self, state, @intFromEnum(full_if.ast.then_expr), current_cfg, scope.conditional());
                    }
                    if (full_if.ast.else_expr.unwrap()) |else_node| {
                        if (full_if.error_token) |tok| try _Engine.payloads.bindPayloadUnknown(self, &in_else, tok, current_cfg);
                        try scanDeferredBody(self, &in_else, @intFromEnum(else_node), current_cfg, scope.conditional());
                        if (full_if.error_token) |tok| try in_else.resetRegion(_Engine.payloads.payloadVar(self, tok));
                        try state.adoptPendingReleases(&in_else);
                    }
                },
                .@"while", .while_simple, .while_cont => {
                    const full_while = tree.fullWhile(@enumFromInt(node)) orelse return;
                    if (full_while.payload_token) |tok| {
                        try _Engine.payloads.bindPayloadAlias(self, state, tok, @intFromEnum(full_while.ast.cond_expr), current_cfg);
                        try scanDeferredBody(self, state, @intFromEnum(full_while.ast.then_expr), current_cfg, scope.conditional());
                        try state.resetRegion(_Engine.payloads.payloadVar(self, tok));
                    } else {
                        try scanDeferredBody(self, state, @intFromEnum(full_while.ast.then_expr), current_cfg, scope.conditional());
                    }
                    if (full_while.ast.else_expr.unwrap()) |else_node| {
                        if (full_while.error_token) |tok| {
                            try _Engine.payloads.bindPayloadUnknown(self, state, tok, current_cfg);
                            try scanDeferredBody(self, state, @intFromEnum(else_node), current_cfg, scope.conditional());
                            try state.resetRegion(_Engine.payloads.payloadVar(self, tok));
                        } else {
                            try scanDeferredBody(self, state, @intFromEnum(else_node), current_cfg, scope.conditional());
                        }
                    }
                },
                .@"for", .for_simple => {
                    const full_for = tree.fullFor(@enumFromInt(node)) orelse return;
                    if (full_for.payload_token != 0) {
                        try _Engine.payloads.bindForPayloads(self, state, full_for.payload_token, current_cfg);
                        try scanDeferredBody(self, state, @intFromEnum(full_for.ast.then_expr), current_cfg, scope.conditional());
                    } else {
                        try scanDeferredBody(self, state, @intFromEnum(full_for.ast.then_expr), current_cfg, scope.conditional());
                    }
                    if (full_for.ast.else_expr.unwrap()) |else_node| {
                        try scanDeferredBody(self, state, @intFromEnum(else_node), current_cfg, scope.conditional());
                    }
                },
                .@"switch", .switch_comma => {
                    const full_switch = tree.switchFull(@enumFromInt(node));
                    try pendingReleasesIn(self, state, @intFromEnum(full_switch.ast.condition), current_cfg, scope);
                    var before = try state.clone(self.allocator);
                    defer before.deinit();
                    for (full_switch.ast.cases) |case_node| {
                        const full_case = tree.fullSwitchCase(case_node) orelse continue;
                        var in_case = try before.clone(self.allocator);
                        defer in_case.deinit();
                        try scanDeferredBody(self, &in_case, @intFromEnum(full_case.ast.target_expr), current_cfg, scope.conditional());
                        try state.adoptPendingReleases(&in_case);
                    }
                },
                else => try pendingReleasesIn(self, state, node, current_cfg, scope),
            }
        }

        fn pendingReleasesIn(
            self: *_Engine,
            state: *ProgramState,
            expr_node: u32,
            current_cfg: *const Cfg,
            scope: Scope,
        ) EngineError!void {
            const calls = try _Engine.resource_calls.releasesIn(self, expr_node);
            defer self.allocator.free(calls);
            for (calls) |call_node| {
                const release = (try _Engine.resource_calls.resolveRelease(self, state, call_node, current_cfg)) orelse continue;
                try state.trackPendingRelease(release.var_id, .{
                    .scope_node = scope.block,
                    .is_certain = scope.is_certain and release.action != .free_owned,
                    .action = if (scope.on_error_only) .on_error else switch (release.action) {
                        .free, .free_owned => .free,
                        .close => .close,
                    },
                });
            }
        }

        /// Find the lexical block whose exit will execute this defer.
        /// A defer fires when its enclosing block terminates, so the "scope" is
        /// the closest block-shaped ancestor (.block*). Returns null if the
        /// defer is not nested under any block (shouldn't happen for valid AST).
        fn findEnclosingBlock(tags: []const std.zig.Ast.Node.Tag, parent_map: []const u32, node: u32) ?u32 {
            var current = node;
            var depth: u32 = 0;
            while (current < parent_map.len and depth < 64) : (depth += 1) {
                const parent = parent_map[current];
                if (parent == 0 or parent >= tags.len) return null;
                switch (tags[parent]) {
                    .block,
                    .block_semicolon,
                    .block_two,
                    .block_two_semicolon,
                    => return parent,
                    else => current = parent,
                }
            }
            return null;
        }
    };
}
