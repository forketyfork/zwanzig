const std = @import("std");
const compat = @import("../../compat.zig");
const Cfg = @import("../../cfg.zig").Cfg;
const ProgramState = @import("../state.zig").ProgramState;
const EngineError = @import("../base.zig").EngineError;

pub fn mixin(comptime _Engine: type) type {
    return struct {
        pub fn applyDeferredReleases(self: *_Engine, state: *ProgramState, defer_node: u32, current_cfg: *const Cfg) EngineError!void {
            const src = self.source orelse return;
            const tree = src.ast() catch return;
            const data = tree.nodes.items(.data);
            const tags = tree.nodes.items(.tag);
            if (defer_node >= data.len) return;
            const body_node = @intFromEnum(data[defer_node].node);
            const parent_map = try self.getParentMap(tree);
            const scope_node = findEnclosingBlock(tags, parent_map, defer_node);
            try scanDeferredBody(self, state, body_node, current_cfg, false, scope_node);
        }

        pub fn applyErrdeferredReleases(self: *_Engine, state: *ProgramState, defer_node: u32, current_cfg: *const Cfg) EngineError!void {
            const src = self.source orelse return;
            const tree = src.ast() catch return;
            const data = tree.nodes.items(.data);
            const tags = tree.nodes.items(.tag);
            if (defer_node >= data.len) return;
            const body_node = @intFromEnum(compat.errdeferData(data[defer_node]).body_node);
            if (body_node == 0) return;
            const parent_map = try self.getParentMap(tree);
            const scope_node = findErrdeferScope(tags, parent_map, defer_node);
            try scanDeferredBody(self, state, body_node, current_cfg, true, scope_node);
        }

        pub fn scanDeferredBody(
            self: *_Engine,
            state: *ProgramState,
            node: u32,
            current_cfg: *const Cfg,
            error_only: bool,
            scope_node: ?u32,
        ) EngineError!void {
            const src = self.source orelse return;
            const tree = src.ast() catch return;
            const tags = tree.nodes.items(.tag);
            const datas = tree.nodes.items(.data);

            if (node == 0 or node >= tags.len) return;

            switch (tags[node]) {
                .assign => try scanDeferredBody(self, state, @intFromEnum(datas[node].node_and_node[1]), current_cfg, error_only, scope_node),
                .@"catch" => {
                    const operand, const handler = datas[node].node_and_node;
                    var on_error = try state.clone(self.allocator);
                    defer on_error.deinit();
                    try scanDeferredBody(self, state, @intFromEnum(operand), current_cfg, error_only, scope_node);
                    try scanDeferredBody(self, &on_error, @intFromEnum(handler), current_cfg, error_only, scope_node);
                    try state.adoptDeferred(&on_error);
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

                    for (statements) |stmt| {
                        try scanDeferredBody(self, state, stmt, current_cfg, error_only, scope_node);
                    }
                },
                .@"if", .if_simple => {
                    const full_if = tree.fullIf(@enumFromInt(node)) orelse return;
                    try deferReleasesIn(self, state, @intFromEnum(full_if.ast.cond_expr), current_cfg, error_only, scope_node);
                    var in_else = try state.clone(self.allocator);
                    defer in_else.deinit();
                    if (full_if.payload_token) |tok| {
                        try _Engine.payloads.bindPayloadAlias(self, state, tok, @intFromEnum(full_if.ast.cond_expr), current_cfg);
                        try scanDeferredBody(self, state, @intFromEnum(full_if.ast.then_expr), current_cfg, error_only, scope_node);
                        state.resetRegion(_Engine.payloads.payloadVar(self, tok));
                    } else {
                        try scanDeferredBody(self, state, @intFromEnum(full_if.ast.then_expr), current_cfg, error_only, scope_node);
                    }
                    if (full_if.ast.else_expr.unwrap()) |else_node| {
                        if (full_if.error_token) |tok| try _Engine.payloads.bindPayloadUnknown(self, &in_else, tok, current_cfg);
                        try scanDeferredBody(self, &in_else, @intFromEnum(else_node), current_cfg, error_only, scope_node);
                        if (full_if.error_token) |tok| in_else.resetRegion(_Engine.payloads.payloadVar(self, tok));
                        try state.adoptDeferred(&in_else);
                    }
                },
                .@"while", .while_simple, .while_cont => {
                    const full_while = tree.fullWhile(@enumFromInt(node)) orelse return;
                    if (full_while.payload_token) |tok| {
                        try _Engine.payloads.bindPayloadAlias(self, state, tok, @intFromEnum(full_while.ast.cond_expr), current_cfg);
                        try scanDeferredBody(self, state, @intFromEnum(full_while.ast.then_expr), current_cfg, error_only, scope_node);
                        state.resetRegion(_Engine.payloads.payloadVar(self, tok));
                    } else {
                        try scanDeferredBody(self, state, @intFromEnum(full_while.ast.then_expr), current_cfg, error_only, scope_node);
                    }
                    if (full_while.ast.else_expr.unwrap()) |else_node| {
                        if (full_while.error_token) |tok| {
                            try _Engine.payloads.bindPayloadUnknown(self, state, tok, current_cfg);
                            try scanDeferredBody(self, state, @intFromEnum(else_node), current_cfg, error_only, scope_node);
                            state.resetRegion(_Engine.payloads.payloadVar(self, tok));
                        } else {
                            try scanDeferredBody(self, state, @intFromEnum(else_node), current_cfg, error_only, scope_node);
                        }
                    }
                },
                .@"for", .for_simple => {
                    const full_for = tree.fullFor(@enumFromInt(node)) orelse return;
                    if (full_for.payload_token != 0) {
                        try _Engine.payloads.bindForPayloads(self, state, full_for.payload_token, current_cfg);
                        try scanDeferredBody(self, state, @intFromEnum(full_for.ast.then_expr), current_cfg, error_only, scope_node);
                    } else {
                        try scanDeferredBody(self, state, @intFromEnum(full_for.ast.then_expr), current_cfg, error_only, scope_node);
                    }
                    if (full_for.ast.else_expr.unwrap()) |else_node| {
                        try scanDeferredBody(self, state, @intFromEnum(else_node), current_cfg, error_only, scope_node);
                    }
                },
                .@"switch", .switch_comma => {
                    const full_switch = tree.switchFull(@enumFromInt(node));
                    try deferReleasesIn(self, state, @intFromEnum(full_switch.ast.condition), current_cfg, error_only, scope_node);
                    var before = try state.clone(self.allocator);
                    defer before.deinit();
                    for (full_switch.ast.cases) |case_node| {
                        const full_case = tree.fullSwitchCase(case_node) orelse continue;
                        var in_case = try before.clone(self.allocator);
                        defer in_case.deinit();
                        try scanDeferredBody(self, &in_case, @intFromEnum(full_case.ast.target_expr), current_cfg, error_only, scope_node);
                        try state.adoptDeferred(&in_case);
                    }
                },
                else => try deferReleasesIn(self, state, node, current_cfg, error_only, scope_node),
            }
        }

        fn deferReleasesIn(
            self: *_Engine,
            state: *ProgramState,
            expr_node: u32,
            current_cfg: *const Cfg,
            error_only: bool,
            scope_node: ?u32,
        ) EngineError!void {
            const calls = try _Engine.resource_calls.releasesIn(self, expr_node);
            defer self.allocator.free(calls);
            // A deferred call that is not a release may still end what it gets: `defer node.deinit()`.
            if (calls.len == 0 and !error_only) try _Engine.regions.applyCalls(self, state, expr_node, current_cfg);
            for (calls) |call_node| {
                const release = (try _Engine.resource_calls.resolveRelease(self, state, call_node, current_cfg)) orelse {
                    try _Engine.resource_calls.forgetUnresolved(self, state, call_node, current_cfg);
                    if (!error_only) try _Engine.regions.applyCalls(self, state, call_node, current_cfg);
                    continue;
                };
                if (!error_only) try _Engine.ownership.releaseHeld(self, state, release.target, current_cfg);
                const var_id = release.var_id;
                const call_token = release.call_token;
                switch (release.action) {
                    .free => if (error_only)
                        try state.trackErrdeferredFree(var_id, call_token, scope_node)
                    else
                        try state.trackDeferredFree(var_id, call_token, scope_node),
                    .free_owned => if (error_only)
                        try state.trackErrdeferredFreeOwned(var_id, call_token, scope_node)
                    else
                        try state.trackDeferredFreeOwned(var_id, call_token, scope_node),
                    .close => if (error_only)
                        try state.trackErrdeferredClose(var_id, call_token, scope_node)
                    else
                        try state.trackDeferredClose(var_id, call_token, scope_node),
                }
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

        fn findErrdeferScope(tags: []const std.zig.Ast.Node.Tag, parent_map: []const u32, node: u32) ?u32 {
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
                    .@"if",
                    .if_simple,
                    .@"while",
                    .while_simple,
                    .while_cont,
                    .@"for",
                    .for_simple,
                    .@"switch",
                    .switch_comma,
                    .fn_decl,
                    .test_decl,
                    => return parent,
                    else => current = parent,
                }
            }
            return null;
        }
    };
}
